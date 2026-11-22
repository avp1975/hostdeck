import Foundation

func loc(_ key: String.LocalizationValue) -> String { Localized.string(key, bundle: .module) }
