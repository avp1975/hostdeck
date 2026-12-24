import Foundation
import HostdeckCore

/// Decides how file names on an FTP server are turned into text and back.
///
/// Round-trip guarantee: for every name this codec decoded, `encode(decode(bytes)) == bytes`. Decoded names whose
/// bytes `encoding` would not reproduce are remembered, so `encode` restores them exactly. (Caveat: two different
/// byte names with the same text share one entry; the later one wins.)
///
/// «Auto» decodes per name: valid UTF-8 as UTF-8, otherwise Windows-1251 when the editor's heuristic accepts the
/// name's bytes, otherwise ISO Latin-1 (lossless for bytes). Servers that announce `UTF8` and serve cp1251 bytes
/// (vsftpd, many hostings) are common, so the names, not the announcement, decide. `encoding` (used for new names) is
/// settled by the first sample that has non-ASCII bytes.
final class FTPNameCodec: @unchecked Sendable {
    private let auto: Bool
    private let lock = NSLock()
    private var current: String.Encoding
    private var settled: Bool
    private var known: [ExactText: Data] = [:]

    init(encoding: String.Encoding) {
        auto = false
        current = encoding
        settled = true
    }

    private init(autoWith sample: [Data]) {
        auto = true
        current = .utf8
        settled = false
        settle(sample: sample)
    }

    /// The encoding for names this codec did not decode (new folders, uploads, rename targets).
    var encoding: String.Encoding {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    static func resolve(setting: NameEncoding, sample: [Data]) -> FTPNameCodec {
        switch setting {
        case .utf8: FTPNameCodec(encoding: .utf8)
        case .windows1251: FTPNameCodec(encoding: .windowsCP1251)
        case .auto: FTPNameCodec(autoWith: sample)
        }
    }

    /// «Auto» only, once: the first sample with non-ASCII bytes sets `encoding` — UTF-8 if all its names are valid
    /// UTF-8, otherwise Windows-1251 or ISO Latin-1 by the heuristic over the other names. ASCII-only samples are
    /// no evidence and change nothing.
    func settle(sample: [Data]) {
        guard auto, sample.contains(where: { $0.contains { $0 >= 0x80 } }) else { return }
        let notUTF8 = sample.filter { String(data: $0, encoding: .utf8) == nil }
        let joined = notUTF8.reduce(into: [UInt8]()) { $0.append(contentsOf: $1) }
        let encoding: String.Encoding = notUTF8.isEmpty ? .utf8
            : TextHeuristics.looksLikeCp1251(joined) ? .windowsCP1251 : .isoLatin1
        lock.lock()
        defer { lock.unlock() }
        guard !settled else { return }
        settled = true
        current = encoding
    }

    func decode(_ d: Data) -> String {
        let encoding = self.encoding
        let s = text(d)
        // Auto: every non-ASCII name is remembered, as `encoding` may still change.
        if s.data(using: encoding) != d || (auto && d.contains { $0 >= 0x80 }) {
            lock.lock()
            known[ExactText(s)] = d
            lock.unlock()
        }
        return s
    }

    /// `d` as text the way `decode` reads it, without remembering it (reply lines, messages).
    func text(_ d: Data) -> String {
        let candidates: [String.Encoding] = auto
            ? [.utf8] + (TextHeuristics.looksLikeCp1251(Array(d)) ? [.windowsCP1251] : [])
            : [encoding]
        return candidates.lazy
            .compactMap { e in String(data: d, encoding: e).flatMap { $0.data(using: e) == d ? $0 : nil } }
            .first ?? String(data: d, encoding: .isoLatin1) ?? ""
    }

    /// Encodes a name or a whole path; `/`-separated components are encoded one by one.
    func encode(_ s: String) -> Data? {
        let encoding = self.encoding
        var out = Data()
        for (i, comp) in s.utf8.split(separator: 0x2F, omittingEmptySubsequences: false).enumerated() {
            if i > 0 { out.append(0x2F) }
            let c = String(Substring(comp))
            lock.lock()
            let remembered = known[ExactText(c)]
            lock.unlock()
            if let remembered { out.append(remembered) }
            else if let d = c.data(using: encoding) { out.append(d) }
            else { return nil }
        }
        return out
    }
}
