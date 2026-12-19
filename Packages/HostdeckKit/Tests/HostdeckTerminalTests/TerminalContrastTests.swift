import AppKit
@testable import HostdeckTerminal
@testable import SwiftTerm
import Testing

/// Every standard colour a program writes in must be readable in both themes.
@MainActor
@Suite(.english)
struct TerminalContrastTests {
    private nonisolated static let esc = "\u{1B}"

    private func luminance(_ color: NSColor) -> Double {
        func linear(_ value: CGFloat) -> Double {
            let value = Double(value)
            return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
    }

    /// The contrast of the drawn text with its background: the most common colour of the first
    /// line is the background, the one farthest from it is the inside of the letters.
    private func drawnContrast(_ text: String, _ appearance: NSAppearance.Name, minimum: CGFloat? = nil) throws -> Double {
        let view = HostdeckTerminalView(
            frame: NSRect(x: 0, y: 0, width: 400, height: 120),
            font: NSFont.monospacedSystemFont(ofSize: 24, weight: .bold))
        view.appearance = NSAppearance(named: appearance)
        view.viewDidChangeEffectiveAppearance()
        if let minimum { view.minimumContrastRatio = minimum }
        view.feed(text: "\(Self.esc)[?25l" + text)
        // Outside a window nothing asks for a frame.
        view.frameTick()
        let drawn = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: drawn)
        // The layer under the text has the background, the drawing itself does not.
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        view.nativeBackgroundColor.setFill()
        view.bounds.fill()
        drawn.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        let scale = CGFloat(image.pixelsHigh) / view.bounds.height
        let width = Int(view.cellSize.width * 8 * scale), height = Int(view.cellSize.height * scale)
        var counts: [Double: Int] = [:]
        for x in 0..<width {
            for y in 0..<height {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                counts[luminance(color), default: 0] += 1
            }
        }
        let background = try #require(counts.max { $0.value < $1.value }?.key)
        return counts.keys.map { (max($0, background) + 0.05) / (min($0, background) + 0.05) }.max() ?? 1
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua], Array(30...37) + Array(90...97))
    func standardColorsAreReadable(_ appearance: NSAppearance.Name, _ code: Int) throws {
        // A little less than the setting: the drawn pixels are rounded.
        #expect(try drawnContrast("\(Self.esc)[\(code)mIIIIIIII", appearance) >= 4.3)
    }

    @Test func boldBlueOfAPromptIsReadableOnDark() throws {
        let prompt = "\(Self.esc)[01;34mIIIIIIII"
        #expect(try drawnContrast(prompt, .darkAqua, minimum: 1) < 3)
        #expect(try drawnContrast(prompt, .darkAqua) >= 4.3)
    }
}
