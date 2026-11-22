import AppKit
import SwiftUI

/// A remote image fitted into the window (never enlarged past its own size), with its size in
/// pixels and bytes.
struct ImagePreview: View {
    let image: NSImage
    let pixels: CGSize
    let byteCount: Int

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: max(pixels.width, 1), maxHeight: max(pixels.height, 1))
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
        }
    }

    /// "640 × 480 px · 12 KB (12,345 bytes)".
    private var caption: String {
        String(localized: "\(Int(pixels.width)) × \(Int(pixels.height)) px · \(FileInfoView.sizeText(Int64(byteCount)))")
    }

    /// The image and its size in pixels (of its largest representation); nil if AppKit cannot
    /// read it.
    static func decode(_ data: Data) -> (NSImage, CGSize)? {
        guard let image = NSImage(data: data), image.isValid else { return nil }
        let largest = image.representations.max { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }
        let pixels: CGSize
        if let largest, largest.pixelsWide > 0, largest.pixelsHigh > 0 {
            pixels = CGSize(width: largest.pixelsWide, height: largest.pixelsHigh)
        } else {
            pixels = image.size
        }
        // Shown at one point per pixel at most (not the DPI-scaled size a file may declare).
        image.size = pixels
        return (image, pixels)
    }
}
