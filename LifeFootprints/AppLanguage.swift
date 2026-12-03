import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"
    case french = "fr"

    var id: String { rawValue }
    var locale: Locale { Locale(identifier: rawValue) }

    func localizedString(_ key: String) -> String {
        let bundle = Bundle.main.path(forResource: rawValue, ofType: "lproj")
            .flatMap(Bundle.init(path:)) ?? .main
        return bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    var nativeName: String {
        switch self {
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁體中文"
        case .english: return "English"
        case .french: return "Français"
        }
    }

    static func syncAppleLanguages(_ rawValue: String) {
        guard AppLanguage(rawValue: rawValue) != nil else { return }
        UserDefaults.standard.set([rawValue], forKey: "AppleLanguages")
    }
}
