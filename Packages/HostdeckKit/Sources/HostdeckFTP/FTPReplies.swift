import Foundation

struct FTPReply: Equatable, Sendable {
    var code: Int
    /// Lines with the leading `NNN-`/`NNN ` removed from the first and last line; inner lines as sent.
    var lines: [String]

    /// All lines trimmed and joined with a space.
    var text: String {
        lines.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    }
}

/// Feeds on control-connection lines (with or without CRLF) and yields complete replies.
struct FTPReplyParser {
    private var code: Int?
    private var lines: [String] = []

    mutating func feed(_ line: Data) -> FTPReply? {
        let raw = String(data: line, encoding: .utf8) ?? String(decoding: line, as: UTF8.self)
        let s = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))

        if let open = code {
            if let (c, sep, rest) = Self.split(s), c == open, sep == " " {
                lines.append(rest)
                let reply = FTPReply(code: open, lines: lines)
                code = nil
                lines = []
                return reply
            }
            lines.append(s)
            return nil
        }
        guard let (c, sep, rest) = Self.split(s) else { return nil }
        if sep == "-" {
            code = c
            lines = [rest]
            return nil
        }
        return FTPReply(code: c, lines: [rest])
    }

    /// `NNN` followed by space or `-` (or nothing).
    private static func split(_ s: String) -> (Int, Character, String)? {
        let u = Array(s.utf8)
        guard u.count >= 3, u[0...2].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let code = Int(String(decoding: u[0...2], as: UTF8.self)) else { return nil }
        if u.count == 3 { return (code, " ", "") }
        guard u[3] == 0x20 || u[3] == 0x2D else { return nil }
        return (code, u[3] == 0x20 ? " " : "-", String(decoding: u[4...], as: UTF8.self))
    }
}

enum FTPPassive {
    /// `229 Entering Extended Passive Mode (|||port|)`.
    static func parseEPSV(_ r: FTPReply) -> Int? {
        let t = r.text
        guard let open = t.firstIndex(of: "("), let close = t.lastIndex(of: ")"), open < close else { return nil }
        let inner = t[t.index(after: open)..<close]
        guard let delim = inner.first else { return nil }
        let parts = inner.split(separator: delim, omittingEmptySubsequences: false)
        guard parts.count >= 5, let port = Int(parts[3]), (1...65535).contains(port) else { return nil }
        return port
    }

    /// `227 Entering Passive Mode (h1,h2,h3,h4,p1,p2)`.
    static func parsePASV(_ r: FTPReply) -> (host: String, port: Int)? {
        guard let m = r.text.firstMatch(of: /(\d+),(\d+),(\d+),(\d+),(\d+),(\d+)/) else { return nil }
        let nums = [m.1, m.2, m.3, m.4, m.5, m.6].compactMap { Int($0) }
        guard nums.count == 6, nums.allSatisfy({ $0 <= 255 }) else { return nil }
        let port = nums[4] * 256 + nums[5]
        guard port > 0 else { return nil }
        return (nums[0...3].map(String.init).joined(separator: "."), port)
    }

    /// Host to open the data connection to. Private, loopback and 0.0.0.0 PASV addresses, and any address
    /// other than the control connection's peer, are replaced by the control host.
    static func dataHost(pasvHost: String, controlHost: String, controlPeerIP: String?) -> String {
        if isNonRoutable(pasvHost) { return controlHost }
        if let peer = controlPeerIP, pasvHost == peer { return peer }
        return controlHost
    }

    private static func isNonRoutable(_ host: String) -> Bool {
        let o = host.split(separator: ".").compactMap { Int($0) }
        guard o.count == 4 else { return true }
        switch (o[0], o[1]) {
        case (10, _), (127, _), (192, 168): return true
        case (172, 16...31): return true
        case (0, _): return o == [0, 0, 0, 0]
        default: return false
        }
    }
}

struct FTPFeatures: Equatable, Sendable {
    var utf8 = false, mlsd = false, mlst = false, size = false, mdtm = false, mfmt = false, epsv = false

    init() {}

    /// From the reply to `FEAT`; `MLST` implies `MLSD` support (servers advertise only `MLST`). FTPFileSystem must
    /// fall back to `LIST` when `MLSD` is refused anyway.
    init(feat: FTPReply) {
        for raw in feat.lines {
            let word = raw.trimmingCharacters(in: .whitespaces).uppercased()
            let name = word.split(separator: " ").first.map(String.init) ?? ""
            switch name {
            case "UTF8": utf8 = true
            case "MLSD": mlsd = true
            case "MLST": mlst = true; mlsd = true
            case "SIZE": size = true
            case "MDTM": mdtm = true
            case "MFMT": mfmt = true
            case "EPSV": epsv = true
            default: break
            }
        }
    }
}

enum FTPTime {
    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    /// `YYYYMMDDhhmmss[.fff]` in UTC.
    static func parseMDTM(_ s: String) -> Date? {
        let parts = s.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let main = Array(parts[0].utf8)
        guard main.count == 14, main.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        func n(_ r: Range<Int>) -> Int { Int(String(decoding: main[r], as: UTF8.self))! }
        let comps = DateComponents(year: n(0..<4), month: n(4..<6), day: n(6..<8),
                                   hour: n(8..<10), minute: n(10..<12), second: n(12..<14))
        let cal = calendar
        guard comps.isValidDate(in: cal), var date = cal.date(from: comps) else { return nil }
        if parts.count == 2 {
            guard !parts[1].isEmpty, parts[1].allSatisfy(\.isASCII), parts[1].allSatisfy(\.isNumber),
                  let frac = Double("0." + parts[1]) else { return nil }
            date.addTimeInterval(frac)
        }
        return date
    }

    /// `YYYYMMDDhhmmss` in UTC, the fraction of a second dropped. nil: the year does not have four digits.
    static func formatMFMT(_ date: Date) -> String? {
        let seconds = date.timeIntervalSince1970.rounded(.down)
        guard seconds.isFinite else { return nil }
        let c = calendar.dateComponents([.era, .year, .month, .day, .hour, .minute, .second],
                                        from: Date(timeIntervalSince1970: seconds))
        guard c.era == 1, let year = c.year, (1...9999).contains(year), let month = c.month, let day = c.day,
              let hour = c.hour, let minute = c.minute, let second = c.second else { return nil }
        return String(format: "%04d%02d%02d%02d%02d%02d", year, month, day, hour, minute, second)
    }
}
