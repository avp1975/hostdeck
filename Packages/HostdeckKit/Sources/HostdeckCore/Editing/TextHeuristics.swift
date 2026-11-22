public enum TextHeuristics {
    /// Cyrillic letters in cp1251 are 0xC0...0xFF, 0xA8 and 0xB8. The file counts as cp1251 when at least 60 % of
    /// the bytes >= 0x80 are such letters. Because accented Latin-1 letters occupy the same 0xC0...0xFF range,
    /// at least 60 % of the high bytes must also sit in runs of two or more (Cyrillic words), whereas accents in
    /// Latin text are isolated between ASCII letters.
    public static func looksLikeCp1251(_ b: [UInt8]) -> Bool {
        var high = 0, cyr = 0, inRun = 0
        for (i, x) in b.enumerated() where x >= 0x80 {
            high += 1
            if x >= 0xC0 || x == 0xA8 || x == 0xB8 { cyr += 1 }
            let prev = i > 0 && b[i - 1] >= 0x80
            let next = i + 1 < b.count && b[i + 1] >= 0x80
            if prev || next { inRun += 1 }
        }
        guard high > 0 else { return false }
        return cyr * 10 >= high * 6 && inRun * 10 >= high * 6
    }
}
