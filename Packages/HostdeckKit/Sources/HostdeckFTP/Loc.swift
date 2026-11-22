import Foundation
import HostdeckCore

func loc(_ key: String.LocalizationValue) -> String { Localized.string(key, bundle: .module) }
