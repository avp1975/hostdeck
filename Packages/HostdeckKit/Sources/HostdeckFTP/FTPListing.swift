import Foundation
import HostdeckCore

/// Directory listing parsers. Lines that cannot be parsed are left out, and so are those whose name is no name of an
/// entry (`RemotePath.isEntryName`): the folder is listed without a pattern, so a server has no reason to put a path in
/// front of the names. The listing says when something was left out.
enum FTPListing {
    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    /// A listing line that names no entry: blank, `total N`, the folder itself or its parent (`.`, `..`,
    /// `type=cdir`/`type=pdir`). A listing whose lines are all of these is an empty folder; a non-empty one that
    /// yields no entry otherwise was not understood.
    static func namesNoEntry(_ raw: Data) -> Bool {
        let b = trimEOL(raw)
        let text = String(decoding: b, as: UTF8.self).lowercased()
        if text.allSatisfy(\.isWhitespace) { return true }
        let words = text.split(separator: " ")
        if words.count == 2, words[0] == "total", Int(words[1]) != nil { return true }
        // Not a file whose name is, or ends, like that, nor a link that leads there.
        let type = typeFact(text)
        let isOther = text.first == "-" || text.first == "l" || (type != nil && type != "dir")
        if !isOther, [" .", " ..", " ./", " ../"].contains(where: text.hasSuffix) { return true }
        return type == "cdir" || type == "pdir"
    }

    /// The value of `type` in the facts of a line, up to a `;` or a space.
    private static func typeFact(_ line: String) -> Substring? {
        for fact in line.split(separator: ";") where fact.hasPrefix("type=") {
            return fact.dropFirst(5).prefix { $0 != " " }
        }
        return nil
    }

    // MARK: LIST

    static func parseLIST(_ lines: [Data], folder: String, codec: FTPNameCodec, now: Date) -> RemoteListing {
        parse(lines) { line in
            parseUnix(line, folder: folder, codec: codec, now: now) ?? parseWindows(line, folder: folder, codec: codec)
        }
    }

    /// What a line was understood as.
    private enum Line {
        /// `isCertain`: false when the name may begin somewhere else.
        case entry(RemoteItem, isCertain: Bool)
        /// The folder that is listed, or the one above it.
        case ownFolder
        /// It has something else for a name than a name (`RemotePath.isEntryName`).
        case noName

        init(notAName name: String, _ kind: RemoteItemKind) {
            self = kind == .directory && (name == "." || name == "..") ? .ownFolder : .noName
        }
    }

    /// `read` gives nil for a line it does not take. Unless such a line names no entry, there is something in the folder
    /// that the listing does not have. So there is when something has no name, or when it is not certain where that begins.
    private static func parse(_ lines: [Data], _ read: ([UInt8]) -> Line?) -> RemoteListing {
        var listing = RemoteListing(items: [])
        for line in lines {
            switch read(trimEOL(line)) {
            case let .entry(item, isCertain)?:
                listing.items.append(item)
                if !isCertain { listing.isIncomplete = true }
            case .ownFolder?: break
            case .noName?: listing.isIncomplete = true
            case nil: if !namesNoEntry(line) { listing.isIncomplete = true }
            }
        }
        return listing
    }

    private static func trimEOL(_ d: Data) -> [UInt8] {
        var b = Array(d)
        while let l = b.last, l == 0x0A || l == 0x0D { b.removeLast() }
        return b
    }

    /// Next space-delimited token starting at `i` (leading spaces skipped); returns the token and the index
    /// just after it.
    private static func token(_ b: [UInt8], _ i: Int) -> (String, Int)? {
        var s = i
        while s < b.count, b[s] == 0x20 { s += 1 }
        guard s < b.count else { return nil }
        var e = s
        while e < b.count, b[e] != 0x20 { e += 1 }
        return (String(decoding: b[s..<e], as: UTF8.self), e)
    }

    private static func parseUnix(_ b: [UInt8], folder: String, codec: FTPNameCodec, now: Date) -> Line? {
        var idx = 0
        var t: [String] = []
        func take(_ n: Int) -> Bool {
            for _ in 0..<n {
                guard let (tok, next) = token(b, idx) else { return false }
                t.append(tok)
                idx = next
            }
            return true
        }
        // perms links owner [group] size month day time-or-year; some servers omit the group column.
        guard take(5) else { return nil }
        let groupLess = months.contains(t[4].lowercased()) && Int(t[3]) != nil
        guard take(groupLess ? 2 : 3) else { return nil }
        let owner = t[2]
        let group: String? = groupLess ? nil : t[3]
        let off = groupLess ? 0 : 1
        let perms = t[0]
        guard perms.count >= 10, let typeChar = perms.first, "-dlcbpsD".contains(typeChar),
              let size = UInt64(t[3 + off]),
              let month = months.firstIndex(of: t[4 + off].lowercased()).map({ $0 + 1 }),
              let day = Int(t[5 + off]), (1...31).contains(day),
              idx < b.count, b[idx] == 0x20,
              let modified = unixDate(month: month, day: day, field: t[6 + off], now: now) else { return nil }

        var nameBytes = Array(b[(idx + 1)...])
        let kind: RemoteItemKind
        switch typeChar {
        case "d":
            kind = .directory
            nameBytes = Array(RemotePath.folderName(nameBytes))
        case "l":
            kind = .symlink(target: nil)
            let arrow = Array(" -> ".utf8)
            // The target may be a path with an arrow in it; the name ends before the first slash.
            let beforeSlash = Array(nameBytes.prefix { $0 != UInt8(ascii: "/") })
            if let r = lastRange(of: arrow, in: beforeSlash) { nameBytes = Array(nameBytes[..<r]) }
        case "-": kind = .file
        default: kind = .other
        }
        let name = codec.decode(Data(nameBytes))
        guard RemotePath.isEntryName(name) else { return Line(notAName: name, kind) }
        return .entry(RemoteItem(path: RemotePath.join(folder, name), name: name, kind: kind, size: size, modified: modified,
                                 permissions: unixPermissions(perms), owner: owner, group: group), isCertain: true)
    }

    /// nil when the components do not form a real date (no rolling over).
    private static func strictDate(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date? {
        let cal = calendar
        let c = DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s)
        guard c.isValidDate(in: cal), let date = cal.date(from: c) else { return nil }
        let back = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard back.year == y, back.month == mo, back.day == d, back.hour == h, back.minute == mi, back.second == s else { return nil }
        return date
    }

    private static func lastRange(of pat: [UInt8], in b: [UInt8]) -> Int? {
        guard b.count >= pat.count else { return nil }
        var i = b.count - pat.count
        while i >= 0 {
            if Array(b[i..<(i + pat.count)]) == pat { return i }
            i -= 1
        }
        return nil
    }

    private static func unixPermissions(_ p: String) -> Permissions? {
        let c = Array(p.dropFirst().prefix(9))
        guard c.count == 9 else { return nil }
        var mode: UInt16 = 0
        for (i, ch) in c.enumerated() {
            let bit: UInt16 = 1 << UInt16(8 - i)
            switch (i % 3, ch) {
            case (0, "r"), (1, "w"): mode |= bit
            case (2, "x"), (2, "s"), (2, "t"): mode |= bit
            default: break
            }
        }
        return Permissions(mode: mode)
    }

    private static func unixDate(month: Int, day: Int, field: String, now: Date) -> Date? {
        if field.contains(":") {
            let hm = field.split(separator: ":").map { Int($0) }
            guard hm.count == 2 || hm.count == 3, !hm.contains(nil) else { return nil }
            let h = hm[0]!, m = hm[1]!, sec = hm.count == 3 ? hm[2]! : 0
            let year = calendar.component(.year, from: now)
            // Feb 29 may only exist in the previous year; a date more than a day ahead belongs to the past year.
            for y in [year, year - 1] {
                guard let d = strictDate(y, month, day, h, m, sec) else { continue }
                if y == year, d.timeIntervalSince(now) > 86_400 { continue }
                return d
            }
            return nil
        }
        guard field.count == 4, let y = Int(field) else { return nil }
        return strictDate(y, month, day)
    }

    private static func parseWindows(_ b: [UInt8], folder: String, codec: FTPNameCodec) -> Line? {
        var idx = 0
        var t: [String] = []
        for _ in 0..<3 {
            guard let (tok, next) = token(b, idx) else { return nil }
            t.append(tok)
            idx = next
        }
        while idx < b.count, b[idx] == 0x20 { idx += 1 }   // IIS pads after <DIR> with many spaces
        guard idx < b.count else { return nil }
        let dateParts = t[0].split(separator: "-")
        guard dateParts.count == 3, let mo = Int(dateParts[0]), let d = Int(dateParts[1]), var y = Int(dateParts[2]) else { return nil }
        if dateParts[2].count == 2 { y += y < 70 ? 2000 : 1900 }
        let time = t[1].uppercased()
        let meridiem = time.hasSuffix("AM") || time.hasSuffix("PM")
        let hm = (meridiem ? time.dropLast(2) : Substring(time)).split(separator: ":")
        guard hm.count == 2, var h = Int(hm[0]), let m = Int(hm[1]) else { return nil }
        if meridiem {
            guard (1...12).contains(h) else { return nil }
            h %= 12
            if time.hasSuffix("PM") { h += 12 }
        }
        guard let modified = strictDate(y, mo, d, h, m) else { return nil }

        let kind: RemoteItemKind
        var size: UInt64?
        if t[2].uppercased() == "<DIR>" {
            kind = .directory
        } else if let s = UInt64(t[2]) {
            kind = .file
            size = s
        } else {
            return nil
        }
        let nameBytes = kind == .directory ? RemotePath.folderName(b[idx...]) : b[idx...]
        let name = codec.decode(Data(nameBytes))
        guard RemotePath.isEntryName(name) else { return Line(notAName: name, kind) }
        return .entry(RemoteItem(path: RemotePath.join(folder, name), name: name, kind: kind, size: size, modified: modified), isCertain: true)
    }

    // MARK: MLSD / MLST

    static func parseMLSD(_ lines: [Data], folder: String, codec: FTPNameCodec) -> RemoteListing {
        parse(lines) { parseFacts($0, folder: folder, path: nil, codec: codec) }
    }

    /// One fact line from an `MLST` reply (a leading space, as in the reply, is tolerated).
    static func parseMLSTFacts(_ line: Data, path: String, codec: FTPNameCodec) -> RemoteItem? {
        var b = trimEOL(line)
        while b.first == 0x20 { b.removeFirst() }
        guard case let .entry(item, isCertain)? = parseFacts(b, folder: RemotePath.parent(path), path: path, codec: codec), isCertain
        else { return nil }
        return item
    }

    /// The item of an `MLST` reply line for `path`, from its facts alone: the name in the line is not read (the
    /// reply is text already, and `path` says it).
    static func parseMLSTFacts(text line: String, path: String) -> RemoteItem? {
        guard let (facts, _, isCertain) = split(Array(line.drop { $0 == " " }.utf8)), isCertain else { return nil }
        return item(facts: values(of: facts), name: RemotePath.lastName(path), path: path)
    }

    /// Facts and name are separated by the first `; `. A fact may have spaces in it: the target of a link, the name of
    /// a group. Some servers leave out the last `;`: then the facts end at the first space, or, when the name has a `; `
    /// in it, at the space in a fact that never has one.
    ///
    /// `isCertain`: false when there seem to be facts in the name, as after a link target with a `; ` in it, or the
    /// name may have begun earlier.
    private static func split(_ b: [UInt8]) -> (facts: String, name: ArraySlice<UInt8>, isCertain: Bool)? {
        let semicolon = UInt8(ascii: ";"), space = UInt8(ascii: " ")
        func end(of b: ArraySlice<UInt8>) -> Int? {
            b.indices.first { b[$0] == space && $0 > b.startIndex && b[$0 - 1] == semicolon }
        }
        let looked: ArraySlice<UInt8>?
        var at: Int, isCertain = true
        if let first = end(of: b[...]) {
            at = first
            if let earlier = endOfPlainFact(b[..<first]) {
                at = earlier
                isCertain = !b[..<earlier].contains(space)
            }
            // Only a part that ends with `; ` can have been facts.
            let name = b[(at + 1)...]
            looked = end(of: name).map { name[..<$0] }
        } else {
            guard let first = b.firstIndex(of: space) else { return nil }
            at = first
            let name = b[(at + 1)...]
            looked = name.contains(semicolon) ? name : nil
        }
        if let looked, looksLikeFacts(looked) { isCertain = false }
        return (String(decoding: b[..<at], as: UTF8.self), b[(at + 1)...], isCertain)
    }

    /// The first space in the value of a fact that has none: a size, a date, a plain type.
    private static func endOfPlainFact(_ facts: ArraySlice<UInt8>) -> Int? {
        for fact in facts.split(separator: UInt8(ascii: ";")) {
            guard let at = fact.firstIndex(of: UInt8(ascii: " ")) else { continue }
            let plain = String(decoding: fact[..<at], as: UTF8.self).lowercased()
            if plain.hasPrefix("size=") || plain.hasPrefix("modify=")
                || ["type=file", "type=dir", "type=cdir", "type=pdir"].contains(plain) { return at }
        }
        return nil
    }

    private static func looksLikeFacts(_ text: ArraySlice<UInt8>) -> Bool {
        text.split(separator: UInt8(ascii: ";")).contains { part in
            guard let equals = part.firstIndex(of: UInt8(ascii: "=")), equals > part.startIndex else { return false }
            return part[..<equals].allSatisfy {
                isalnum(Int32($0)) != 0 || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
            }
        }
    }

    private static func parseFacts(_ b: [UInt8], folder: String, path: String?, codec: FTPNameCodec) -> Line? {
        guard let (text, name, isCertain) = split(b) else { return nil }
        let facts = values(of: text)
        let isFolder = facts["type"]?.lowercased() == "dir"
        var rawName = codec.decode(Data(isFolder ? RemotePath.folderName(name) : name))
        if path != nil, let slash = rawName.utf8.lastIndex(of: 0x2F), rawName.utf8.count > 1 {
            rawName = String(rawName[rawName.utf8.index(after: slash)...])
        }
        // nil also for the folder itself, whatever it is called.
        guard let item = item(facts: facts, name: rawName, path: path ?? RemotePath.join(folder, rawName)) else { return nil }
        return RemotePath.isEntryName(rawName) ? .entry(item, isCertain: isCertain) : Line(notAName: rawName, item.kind)
    }

    /// The facts by their names in lower case.
    private static func values(of facts: String) -> [String: String] {
        var f: [String: String] = [:]
        for part in facts.split(separator: ";") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            f[part[..<eq].lowercased()] = String(part[part.index(after: eq)...])
        }
        return f
    }

    private static func item(facts f: [String: String], name: String, path: String) -> RemoteItem? {
        guard let type = f["type"]?.lowercased() else { return nil }
        let kind: RemoteItemKind
        switch type {
        case "file": kind = .file
        case "dir": kind = .directory
        case "cdir", "pdir": return nil
        case _ where type.hasPrefix("os.unix=slink") || type == "os.unix=symlink": kind = .symlink(target: nil)
        default: kind = .other
        }
        return RemoteItem(path: path, name: name, kind: kind,
                          size: f["size"].flatMap { UInt64($0) },
                          modified: f["modify"].flatMap(FTPTime.parseMDTM),
                          permissions: f["unix.mode"].flatMap { Permissions(octal: $0) },
                          owner: f["unix.owner"], group: f["unix.group"])
    }
}
