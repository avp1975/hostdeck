import AppKit
@testable import HostdeckTerminal
import SwiftTerm
import Testing

/// Output from a server (or a file shown with `cat`) must not take the app down. Each of these
/// sequences crashed or hung some version of SwiftTerm. A crash here ends the test run.
@MainActor
@Suite(.english)
struct HostileOutputTests {
    private nonisolated static let esc = "\u{1B}"
    private nonisolated static let end = "\u{1B}\\"

    private func makeView() -> HostdeckTerminalView {
        HostdeckTerminalView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 320),
            font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
    }

    private func screenText(_ view: HostdeckTerminalView) throws -> String {
        let terminal = try #require(view.parsingTerminal)
        return String(decoding: terminal.getBufferAsData(encoding: .utf8), as: UTF8.self)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        // An inline GIF that declares a zero width: its aspect ratio is not a number.
        "\(esc)]1337;File=inline=1;width=5:R0lGODlhAAABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7\u{7}",
        "\(esc)[8;24;80t",
        "\(esc)P q#0~~\(end)",
        "\(esc)Pq#99999999999999999999~\(end)",
        "\(esc)Pq#1!99999999999999999999~\(end)",
        "\(esc)Pq#1!999999999~-\(end)",
        "\(esc)_Ga=T,f=32,s=1,v=1,o=z;AAAA\(end)",
        "\(esc)[5;5H\(esc)_Ga=T,f=32,s=1,v=1,c=999999999999999999;AAD//w==\(end)",
        "\(esc)[5;5H\(esc)_Ga=T,f=32,s=1,v=1,c=9223372036854775807,r=9223372036854775807;AAD//w==\(end)",
        "\(esc)_Ga=d,d=r,x=1,y=4294967296\(end)",
        "\(esc)_Ga=T,f=32,s=1,v=1,r=999999999;AAD//w==\(end)",
        "\(esc)_Ga=T,f=32,s=1,v=1,c=999999999;AAD//w==\(end)",
    ])
    func sequenceIsSurvived(_ sequence: String) throws {
        let view = makeView()
        view.feed(text: sequence)
        view.feed(text: "\(Self.esc)[2J\(Self.esc)[Hstill here")
        #expect(try screenText(view).contains("still here"))
    }

    @Test func statusRequestWithBytesOutsideASCIIIsSurvived() throws {
        let view = makeView()
        view.feed(byteArray: ([0x1B, 0x50, 0x24, 0x71, 0xFF, 0x1B, 0x5C] as [UInt8])[...])
        view.feed(text: "still here")
        #expect(try screenText(view).contains("still here"))
    }

    /// A wide character past the margin, then the panel made narrower.
    @Test func narrowingAfterAWideCharacterInTheLastColumnIsSurvived() throws {
        let view = makeView()
        view.feed(text: "\(Self.esc)[?69h\(Self.esc)[670s\(Self.esc)[F\u{1F600}\n")
        for width in [400.0, 240, 120, 640] {
            view.setFrameSize(NSSize(width: width, height: 320))
        }
        view.feed(text: "\(Self.esc)[?69l\(Self.esc)[2J\(Self.esc)[Hok")
        #expect(try screenText(view).contains("ok"))
    }
}
