import AppKit
import HostdeckCore
import HostdeckTerminal
import SwiftUI

struct TerminalSettingsView: View {
    @Environment(AppModel.self) private var model

    /// Installed fixed-pitch fonts: PostScript name and display name, sorted by display name.
    private static let fixedPitchFonts: [(name: String, title: String)] = {
        let names: [String] = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        let fonts = names.map { name in (name: name, title: NSFont(name: name, size: 12)?.displayName ?? name) }
        return fonts.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }()

    var body: some View {
        @Bindable var preferences = model.preferences
        let range = Preferences.terminalFontSizeRange
        Form {
            Picker("Font", selection: $preferences.terminalFontName) {
                Text("System Monospaced").tag(String?.none)
                Divider()
                ForEach(fontChoices, id: \.name) { font in
                    Text(verbatim: font.title).tag(String?.some(font.name))
                }
            }
            LabeledContent("Size") {
                HStack(spacing: 6) {
                    TextField("Size", value: $preferences.terminalFontSize, format: .number.precision(.fractionLength(0...1)))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 52)
                    Stepper("Size", value: $preferences.terminalFontSize, in: range, step: 1)
                        .labelsHidden()
                }
            }
            LabeledContent("Preview") {
                Text(verbatim: "user@host:~$ ls -la")
                    .font(Font(model.preferredTerminalFont))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.disabled)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }

    /// The fixed-pitch fonts; a saved font that is no longer installed stays selectable so
    /// the pop-up never shows an empty selection.
    private var fontChoices: [(name: String, title: String)] {
        var fonts = Self.fixedPitchFonts
        if let saved = model.preferences.terminalFontName, !fonts.contains(where: { $0.name == saved }) {
            fonts.append((saved, saved))
        }
        return fonts
    }
}
