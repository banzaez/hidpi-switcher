import Foundation

/// Локализует строку из `Localizable.strings` с опциональным форматированием аргументов.
internal func L(_ key: String, _ args: CVarArg...) -> String {
    let format = Bundle.main.localizedString(forKey: key, value: key, table: nil)
    guard !args.isEmpty else { return format }
    return String(format: format, locale: Locale.current, arguments: args)
}
