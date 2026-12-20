import Crypto
import Foundation

/// One-time codes as authenticator apps make them (RFC 6238 over RFC 4226): HMAC-SHA1 of the
/// number of 30-second steps since the epoch. For the tests of servers that ask for a code.
enum TOTP {
    static let step = 30

    /// `secret` as base32 (no padding), the way authenticator apps are given it.
    static func code(base32Secret: String, at date: Date = Date(), stepOffset: Int = 0, digits: Int = 6) -> String {
        code(secret: base32Decode(base32Secret), at: date, stepOffset: stepOffset, digits: digits)
    }

    static func code(secret: [UInt8], at date: Date = Date(), stepOffset: Int = 0, digits: Int = 6) -> String {
        let counter = UInt64(Int(date.timeIntervalSince1970) / step + stepOffset)
        let message = (0..<8).map { UInt8(truncatingIfNeeded: counter >> UInt64(56 - 8 * $0)) }
        let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
        let offset = Int(mac[mac.count - 1] & 0x0f)
        let value = (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16)
            | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
        var digitsText = String(Int(value) % Int((0..<digits).reduce(1) { result, _ in result * 10 }))
        while digitsText.count < digits { digitsText = "0" + digitsText }
        return digitsText
    }

    /// RFC 4648 base32 without padding; characters outside the alphabet are skipped.
    static func base32Decode(_ text: String) -> [UInt8] {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bytes: [UInt8] = []
        var buffer = 0, bits = 0
        for character in text.uppercased() {
            guard let value = alphabet.firstIndex(of: character) else { continue }
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> bits) & 0xff))
                buffer &= (1 << bits) - 1
            }
        }
        return bytes
    }
}
