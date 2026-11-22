import Foundation

/// Looks up user-facing text in a bundle's string tables.
public enum Localized {
    /// When set (tests, previews), text is looked up in that language's `.lproj` of the bundle,
    /// ignoring the system language. nil: the usual lookup by the user's preferred languages.
    public nonisolated(unsafe) static var forcedLanguage: String?

    /// The locale for dates and numbers shown next to localized text: the forced language, else the user's.
    public static var locale: Locale {
        forcedLanguage.map { Locale(identifier: $0) } ?? .current
    }

    public static func string(_ key: String.LocalizationValue, bundle: Bundle) -> String {
        if let language = forcedLanguage,
           let path = bundle.path(forResource: language, ofType: "lproj"),
           let languageBundle = Bundle(path: path) {
            return String(localized: key, bundle: languageBundle, locale: Locale(identifier: language))
        }
        return String(localized: key, bundle: bundle)
    }
}
