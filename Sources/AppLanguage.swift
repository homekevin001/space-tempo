import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    var id: Self { self }

    private static let chinese = Bundle.main.url(forResource: "zh-Hans", withExtension: "lproj")
        .flatMap { Bundle(url: $0) }

    func text(_ key: String) -> String {
        switch self {
        case .system: Bundle.main.localizedString(forKey: key, value: key, table: nil)
        case .simplifiedChinese: Self.chinese?.localizedString(forKey: key, value: key, table: nil) ?? key
        case .english: key
        }
    }

    func title(in language: AppLanguage) -> String {
        switch self {
        case .system: language.text("Follow System")
        case .simplifiedChinese: "简体中文"
        case .english: "English"
        }
    }
}
