import Foundation
import Testing
@testable import HostdeckCore

/// Ukrainian texts of the core package, looked up in its `uk.lproj` directly:
/// `Localized.forcedLanguage` stays as the other suites set it.
@Suite(.english)
struct UkrainianLocalizationTests {
    private static let ukrainianBundle: Bundle? = Bundle.module.path(forResource: "uk", ofType: "lproj")
        .flatMap(Bundle.init(path:))

    private func ukrainian(_ key: String.LocalizationValue) throws -> String {
        let bundle = try #require(Self.ukrainianBundle, "HostdeckCore has no uk.lproj")
        return String(localized: key, bundle: bundle, locale: Locale(identifier: "uk"))
    }

    // Cyrillic is written as escapes (no Cyrillic letters in the sources).
    /// "is being uploaded" (singular) and "are being uploaded" (plural).
    private let uploadingOne = "\u{0412}\u{0438}\u{0432}\u{0430}\u{043D}\u{0442}\u{0430}\u{0436}\u{0443}\u{0454}\u{0442}\u{044C}\u{0441}\u{044F}"
    private let uploadingMany = "\u{0412}\u{0438}\u{0432}\u{0430}\u{043D}\u{0442}\u{0430}\u{0436}\u{0443}\u{044E}\u{0442}\u{044C}\u{0441}\u{044F}"
    /// "object": the one, few and many forms.
    private let objectOne = "\u{043E}\u{0431}\u{2019}\u{0454}\u{043A}\u{0442}"
    private let objectFew = "\u{043E}\u{0431}\u{2019}\u{0454}\u{043A}\u{0442}\u{0438}"
    private let objectMany = "\u{043E}\u{0431}\u{2019}\u{0454}\u{043A}\u{0442}\u{0456}\u{0432}"
    /// "to".
    private let to = "\u{0434}\u{043E}"

    @Test func ukrainianPluralForms() throws {
        for count in [1, 21] {
            #expect(try ukrainian("Uploading \(count) objects to \("www")") == "\(uploadingOne) \(count) \(objectOne) \(to) www")
        }
        for count in [2, 4, 22] {
            #expect(try ukrainian("Uploading \(count) objects to \("www")") == "\(uploadingMany) \(count) \(objectFew) \(to) www")
        }
        for count in [5, 11, 12, 25] {
            #expect(try ukrainian("Uploading \(count) objects to \("www")") == "\(uploadingMany) \(count) \(objectMany) \(to) www")
        }
    }

    /// "3 of 48 items": after "of" the noun is in the genitive, so one and other take the singular
    /// form and few and many the plural one.
    @Test func ukrainianFilteredItemCount() throws {
        let of = "\u{0437}"
        let genitiveOne = "\u{0435}\u{043B}\u{0435}\u{043C}\u{0435}\u{043D}\u{0442}\u{0430}"
        let genitivePlural = "\u{0435}\u{043B}\u{0435}\u{043C}\u{0435}\u{043D}\u{0442}\u{0456}\u{0432}"
        for total in [1, 21, 101] {
            #expect(try ukrainian("\(1) of \(total) items") == "1 \(of) \(total) \(genitiveOne)")
        }
        for total in [2, 4, 22, 5, 11, 12, 25, 48] {
            #expect(try ukrainian("\(3) of \(total) items") == "3 \(of) \(total) \(genitivePlural)")
        }
    }

    /// "4 of 5 names change": the verb goes with the first number, the noun with the second.
    @Test func ukrainianRenameTexts() throws {
        let changesOne = "\u{0417}\u{043C}\u{0456}\u{043D}\u{0438}\u{0442}\u{044C}\u{0441}\u{044F}", changesFew = "\u{0417}\u{043C}\u{0456}\u{043D}\u{044F}\u{0442}\u{044C}\u{0441}\u{044F}", of = "\u{0437}"
        let nameOne = "\u{043D}\u{0430}\u{0437}\u{0432}\u{0438}", nameMany = "\u{043D}\u{0430}\u{0437}\u{0432}"
        #expect(try ukrainian("\(4) of \(5) names change") == "\(changesFew) 4 \(of) 5 \(nameMany)")
        #expect(try ukrainian("\(1) of \(21) names change") == "\(changesOne) 1 \(of) 21 \(nameOne)")
        #expect(try ukrainian("\(48) of \(500) names change") == "\(changesOne) 48 \(of) 500 \(nameMany)")
        let renamed = "\u{041F}\u{0435}\u{0440}\u{0435}\u{0439}\u{043C}\u{0435}\u{043D}\u{043E}\u{0432}\u{0430}\u{043D}\u{043E}", objects = "\u{043E}\u{0431}\u{2019}\u{0454}\u{043A}\u{0442}\u{0456}\u{0432}"
        #expect(try ukrainian("Renamed \(46) of \(48) items") == "\(renamed) 46 \(of) 48 \(objects)")
        for count in [1, 2, 5] {
            #expect(try ukrainian("\(count) names cannot be used").hasPrefix("\(count) "))
        }
    }

    @Test func ukrainianCoreText() throws {
        let english = RemoteError.tlsRequired.userMessage
        let text = try ukrainian("The server requires encryption — choose FTPS.")
        #expect(!text.isEmpty)
        #expect(text != english)
    }
}
