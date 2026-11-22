import AppKit

/// The standard About panel. Name, icon, version and build come from the bundle's Info.plist;
/// the credits add the source link and the license.
@MainActor
enum AboutPanel {
    static func show() {
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits()])
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func credits() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let source = String(localized: "Source code:")
        let license = String(localized: "MIT License")
        let hint = String(localized: "Third-party licenses: Hostdeck ▸ Acknowledgements")
        let link = "github.com/avp1975/hostdeck"

        let text = NSMutableAttributedString(string: "\(source) ", attributes: attributes)
        var linkAttributes = attributes
        linkAttributes[.link] = URL(string: "https://\(link)")
        text.append(NSAttributedString(string: link, attributes: linkAttributes))
        text.append(NSAttributedString(string: "\n\(license)\n\(hint)", attributes: attributes))
        return text
    }
}
