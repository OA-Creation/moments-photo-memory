import Foundation

public enum AnnualAlbum {
    /// Only use an alternative name for the same place. A nearby town alone is
    /// not evidence that the photograph was taken there.
    public static func place(_ original: String?, alternative: String?) -> String? {
        let name = original?.trimmingCharacters(in: .whitespacesAndNewlines)
        let other = alternative?.trimmingCharacters(in: .whitespacesAndNewlines)
        func hasHan(_ text: String?) -> Bool {
            text?.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) } == true
        }
        if !hasHan(name), hasHan(other) { return other }
        return name?.isEmpty == false ? name : other
    }

    public static func caption(date: Date?, timeZone: TimeZone, placeName: String?, locale: Locale) -> String {
        let day = date.map { value in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            if locale.language.languageCode?.identifier == "zh" {
                return "\(calendar.component(.month, from: value)) 月 \(calendar.component(.day, from: value)) 日"
            }
            var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
            style.calendar = calendar
            style.timeZone = timeZone
            style.locale = locale
            return value.formatted(style)
        }
        return [day, placeName?.trimmingCharacters(in: .whitespacesAndNewlines)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
