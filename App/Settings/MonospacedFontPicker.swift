import AppKit
import SwiftUI

/// The font pop-up, size field with stepper and a preview line, shared by the terminal and
/// editor settings: each passes its own bindings.
struct MonospacedFontPicker: View {
    @Binding var name: String?
    @Binding var size: Double
    let sizeRange: ClosedRange<Double>
    let previewText: String
    let previewFont: NSFont

    /// Installed fixed-pitch fonts: PostScript name and display name, sorted by display name.
    private static let fixedPitchFonts: [(name: String, title: String)] = {
        let names: [String] = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        let fonts = names.map { name in (name: name, title: NSFont(name: name, size: 12)?.displayName ?? name) }
        return fonts.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }()

    var body: some View {
        Picker("Font", selection: $name) {
            Text("System Monospaced").tag(String?.none)
            Divider()
            ForEach(fontChoices, id: \.name) { font in
                Text(verbatim: font.title).tag(String?.some(font.name))
            }
        }
        LabeledContent("Size") {
            HStack(spacing: 6) {
                TextField("Size", value: $size, format: .number.precision(.fractionLength(0...1)))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 52)
                Stepper("Size", value: $size, in: sizeRange, step: 1)
                    .labelsHidden()
            }
        }
        LabeledContent("Preview") {
            Text(verbatim: previewText)
                .font(Font(previewFont))
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.disabled)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    /// The fixed-pitch fonts; a saved font that is no longer installed stays selectable so
    /// the pop-up never shows an empty selection.
    private var fontChoices: [(name: String, title: String)] {
        var fonts = Self.fixedPitchFonts
        if let saved = name, !fonts.contains(where: { $0.name == saved }) {
            fonts.append((saved, saved))
        }
        return fonts
    }
}
