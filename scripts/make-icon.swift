// Draws the Hostdeck app icon and writes the AppIcon.appiconset PNGs and Contents.json.
// The icon is three layers: graphite body, amber folder, and a `>_` prompt on the folder.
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
func hex(_ v: UInt32, _ a: CGFloat = 1) -> CGColor {
    rgb(CGFloat((v >> 16) & 0xff), CGFloat((v >> 8) & 0xff), CGFloat(v & 0xff), a)
}

/// Superellipse ("squircle") path approximating the macOS continuous-corner body.
func squircle(_ rect: CGRect, exponent n: CGFloat = 4.5) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    for i in 0...720 {
        let t = CGFloat(i) / 720 * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = rect.midX + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = rect.midY + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
    }
    path.closeSubpath()
    return path
}

func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)

/// Layer 1: the body, 824x824 centred, with a soft shadow in the transparent margin
/// and a vertical gradient (top colour first).
func drawBody(_ ctx: CGContext, top: CGColor, bottom: CGColor) {
    let body = squircle(bodyRect)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 24, color: rgb(0, 0, 0, 0.35))
    ctx.addPath(body); ctx.setFillColor(bottom); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(body); ctx.clip()
    let g = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    ctx.restoreGState()
}

/// Layer 2: the amber folder, a back with a tab and a front panel with a shadow.
func drawFolder(_ ctx: CGContext) {
    let back = CGMutablePath()
    back.addPath(rounded(CGRect(x: 210, y: 250, width: 604, height: 470), 48))
    back.addPath(rounded(CGRect(x: 210, y: 640, width: 260, height: 120), 40))
    ctx.saveGState()
    ctx.addPath(back); ctx.setFillColor(hex(0xc76a00)); ctx.fillPath()
    ctx.restoreGState()

    let front = rounded(CGRect(x: 210, y: 250, width: 604, height: 420), 48)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 8), blur: 18, color: rgb(0, 0, 0, 0.30))
    ctx.addPath(front); ctx.setFillColor(hex(0xf59a1b)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(front); ctx.clip()
    let g = CGGradient(colorsSpace: space, colors: [hex(0xffc04d), hex(0xf08400)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: 512, y: 670), end: CGPoint(x: 512, y: 250), options: [])
    ctx.restoreGState()
}

/// Layer 3: the `>_` prompt drawn with strokes. `origin` = bottom-left of the glyph box, `size` = its height.
func drawPrompt(_ ctx: CGContext, origin: CGPoint, size: CGFloat, color: CGColor) {
    ctx.saveGState()
    ctx.setStrokeColor(color); ctx.setFillColor(color)
    ctx.setLineWidth(size * 0.16); ctx.setLineCap(.round); ctx.setLineJoin(.round)
    let w = size * 0.42
    ctx.move(to: CGPoint(x: origin.x, y: origin.y + size))
    ctx.addLine(to: CGPoint(x: origin.x + w, y: origin.y + size / 2))
    ctx.addLine(to: CGPoint(x: origin.x, y: origin.y))
    ctx.strokePath()
    ctx.move(to: CGPoint(x: origin.x + w + size * 0.22, y: origin.y))
    ctx.addLine(to: CGPoint(x: origin.x + w + size * 0.72, y: origin.y))
    ctx.strokePath()
    ctx.restoreGState()
}

func render(pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                        bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(pixels) / 1024
    ctx.scaleBy(x: k, y: k)
    ctx.interpolationQuality = .high

    drawBody(ctx, top: hex(0x3a3d45), bottom: hex(0x17181c))
    drawFolder(ctx)
    drawPrompt(ctx, origin: CGPoint(x: 330, y: 360), size: 200, color: hex(0x3b2200))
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
