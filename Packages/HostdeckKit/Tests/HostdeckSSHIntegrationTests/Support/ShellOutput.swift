import Foundation
import HostdeckCore

/// Collects a shell's `output` in the background so tests can wait for text with a deadline
/// (never hangs the suite).
final class ShellOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []
    private var isFinished = false
    private var reader: Task<Void, Never>?

    init(_ stream: AsyncStream<[UInt8]>) {
        reader = Task { [weak self] in
            for await chunk in stream {
                guard let self else { return }
                self.lock.withLock { self.bytes += chunk }
            }
            self?.lock.withLock { self?.isFinished = true }
        }
    }

    deinit { reader?.cancel() }

    var finished: Bool { lock.withLock { isFinished } }

    /// Everything so far, as received.
    var bytesSoFar: [UInt8] { lock.withLock { bytes } }

    /// Everything so far, decoded leniently.
    var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }

    /// Output lines with `\r` and terminal escape sequences removed.
    var lines: [String] { ShellOutput.plainLines(text) }

    /// Polls until `predicate` holds or `seconds` pass; returns whether it held.
    @discardableResult
    func wait(seconds: Double = 5, until predicate: (ShellOutput) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if predicate(self) { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return predicate(self)
    }

    func waitForLine(_ line: String, seconds: Double = 5) async -> Bool {
        await wait(seconds: seconds) { $0.lines.contains(line) }
    }

    func waitForFinish(seconds: Double = 5) async -> Bool {
        await wait(seconds: seconds) { $0.finished }
    }

    /// Strips CSI (`ESC [ … final`), OSC (`ESC ] … BEL` / `ESC \`) and two-byte escapes, drops `\r`,
    /// and splits into lines.
    static func plainLines(_ text: String) -> [String] {
        var out = ""
        var scalars = text.unicodeScalars.makeIterator()
        while let c = scalars.next() {
            switch c {
            case "\u{1B}":
                guard let kind = scalars.next() else { break }
                if kind == "[" {
                    while let p = scalars.next(), !(0x40...0x7E).contains(p.value) {}
                } else if kind == "]" {
                    var previous: Unicode.Scalar?
                    while let p = scalars.next() {
                        if p == "\u{07}" || (previous == "\u{1B}" && p == "\\") { break }
                        previous = p
                    }
                } else if kind == "(" || kind == ")" {
                    _ = scalars.next()  // charset designation
                }
            case "\r":
                continue
            default:
                out.unicodeScalars.append(c)
            }
        }
        return out.components(separatedBy: "\n")
    }
}
