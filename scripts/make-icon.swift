// Draws the Hostdeck app icon and writes the AppIcon.appiconset PNGs and Contents.json.
// Usage: swift scripts/make-icon.swift <path to AppIcon.appiconset>
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <appiconset dir>\n".utf8))
    exit(2)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [r / 255, g / 255, b / 255, a])!
}

/// Superellipse ("squircle") path approximating the macOS continuous-corner body.
func squircle(_ rect: CGRect, exponent n: CGFloat = 4.5) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = rect.midX + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = rect.midY + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
    }
    path.closeSubpath()
    return path
}

func card(_ rect: CGRect) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: 64, cornerHeight: 64, transform: nil)
}

func render(pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                        bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(pixels) / 1024
    ctx.scaleBy(x: k, y: k)
    ctx.interpolationQuality = .high

    // Body 824x824 centred, with a soft shadow in the transparent margin.
    let body = squircle(CGRect(x: 100, y: 100, width: 824, height: 824))
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 24, color: rgb(0, 0, 0, 0.35))
    ctx.addPath(body)
    ctx.setFillColor(rgb(20, 60, 160))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space,
                              colors: [rgb(64, 150, 255), rgb(18, 44, 130)] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 300, y: 924), end: CGPoint(x: 724, y: 100),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    // Deck of three host cards, each offset up and to the left of the one in front.
    let w: CGFloat = 540, h: CGFloat = 320
    let cards: [(CGPoint, CGFloat)] = [(CGPoint(x: 212, y: 450), 0.35),
                                       (CGPoint(x: 242, y: 370), 0.62),
                                       (CGPoint(x: 272, y: 290), 1.0)]
    for (origin, alpha) in cards {
        let rect = CGRect(origin: origin, size: CGSize(width: w, height: h))
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 18, color: rgb(0, 20, 80, 0.4))
        ctx.addPath(card(rect))
        ctx.setFillColor(rgb(255, 255, 255, alpha))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // `>_` prompt on the front card.
    let front = CGRect(x: 272, y: 290, width: w, height: h)
    ctx.setStrokeColor(rgb(18, 50, 140))
    ctx.setFillColor(rgb(18, 50, 140))
    ctx.setLineWidth(40)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    let cx = front.minX + 130, cy = front.midY
    ctx.move(to: CGPoint(x: cx, y: cy + 70))
    ctx.addLine(to: CGPoint(x: cx + 80, y: cy))
    ctx.addLine(to: CGPoint(x: cx, y: cy - 70))
    ctx.strokePath()
    ctx.move(to: CGPoint(x: cx + 150, y: cy - 70))
    ctx.addLine(to: CGPoint(x: cx + 270, y: cy - 70))
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
}

var images: [String] = []
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"
        try writePNG(render(pixels: base * scale), to: outDir.appendingPathComponent(name))
        images.append("""
            {"filename":"\(name)","idiom":"mac","scale":"\(scale)x","size":"\(base)x\(base)"}
        """.trimmingCharacters(in: .whitespaces))
    }
}
let contents = "{\n  \"images\" : [\n    " + images.joined(separator: ",\n    ")
    + "\n  ],\n  \"info\" : {\"author\":\"xcode\",\"version\":1}\n}\n"
try contents.write(to: outDir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
