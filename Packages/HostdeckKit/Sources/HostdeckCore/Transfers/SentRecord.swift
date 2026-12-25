import CryptoKit
import Foundation

/// What an upload has sent of a file, kept so that what is on the server can be recognised as (the beginning of)
/// it when the file on the Mac is no longer the same: the first bytes, and a hash of every full block.
struct SentRecord: Sendable {
    static let block = 65_536

    private(set) var length: UInt64 = 0
    /// The first block.
    private var head = Data()
    /// The SHA-256 of every full block, one after another.
    private var hashes = Data()
    /// The block that is not full yet.
    private var unfinished = SHA256()

    /// `data` goes out at `offset`, the end of what was sent before.
    mutating func add(_ data: Data, at offset: UInt64) {
        precondition(offset == length)
        var rest = data[...]
        while !rest.isEmpty {
            let filled = Int(length % UInt64(Self.block))
            let piece = rest.prefix(Self.block - filled)
            if length < UInt64(Self.block) { head.append(piece) }
            unfinished.update(data: piece)
            length += UInt64(piece.count)
            rest = rest.dropFirst(piece.count)
            if filled + piece.count == Self.block {
                hashes.append(contentsOf: unfinished.finalize())
                unfinished = SHA256()
            }
        }
    }

    /// What follows goes out at `offset`: nothing after it is known any more. `piece`: what was sent of the block that
    /// `offset` is in, up to there.
    mutating func cut(to offset: UInt64, endingWith piece: Data) {
        let block = UInt64(Self.block)
        precondition(offset <= length && UInt64(piece.count) == offset % block)
        length = offset
        head = Data(offset < block ? piece : head)
        hashes = Data(hashes.prefix(Int(offset / block) * SHA256.byteCount))
        unfinished = SHA256()
        unfinished.update(data: piece)
    }

    /// Which bytes of a file of `size` bytes on the server tell whether it is what was sent: all when they are less
    /// than a block, every full block of a small file, else the last full block.
    func rangeToCompare(ofFirst size: UInt64) -> Range<UInt64> {
        let block = UInt64(Self.block)
        if size < block { return 0..<size }
        let end = size / block * block
        return (size < FileTransfer.smallestToGoOn ? 0 : end - block)..<end
    }

    /// Whether `data`, read at `offset` in a range from `rangeToCompare`, is what was sent there.
    func matches(_ data: Data, at offset: UInt64) -> Bool {
        guard offset + UInt64(data.count) <= length else { return false }
        if offset == 0, data.count < Self.block { return data == head.prefix(data.count) }
        guard offset % UInt64(Self.block) == 0, data.count % Self.block == 0 else { return false }
        var index = Int(offset / UInt64(Self.block)), rest = data[...]
        while !rest.isEmpty {
            let known = hashes.dropFirst(index * SHA256.byteCount).prefix(SHA256.byteCount)
            guard Data(SHA256.hash(data: rest.prefix(Self.block))) == known else { return false }
            rest = rest.dropFirst(Self.block)
            index += 1
        }
        return true
    }
}
