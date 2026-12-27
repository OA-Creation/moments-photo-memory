import Foundation

/// Canonical per-feature String Catalog names under `macos/Sources/Moments/Resources/`.
///
/// Existing keys remain in `Localizable.xcstrings`. New user-visible strings belong in
/// their feature's String Catalog so parallel branches do not collide on `Localizable.xcstrings`.
///
/// At SwiftUI / `String(localized:)` call sites, pass the table name as a string literal
/// so Xcode's compile-time string extractor (`-emit-localized-strings` and
/// `xcodebuild -exportLocalizations`) writes extracted keys into the feature catalog
/// instead of `Localizable.xcstrings`:
///
///     String(localized: "Translate memory", table: "Translation")
///     Text("Translate memory", tableName: "Translation")
///     LocalizedStringResource("Translate memory", table: "Translation")
///
/// Use `L10nTable` for dynamic `Bundle` lookups and tests that enumerate feature tables.
enum L10nTable: String, CaseIterable, Sendable {
    case friendChapter = "FriendChapter"
    case chapterFriends = "ChapterFriends"
    case mainWindow = "MainWindow"
    case recent = "Recent"
    case review = "Review"
    case settings = "Settings"
    case translation = "Translation"
    case voice = "Voice"

    /// Dynamic lookup helper for keys that are not compile-time string literals.
    func localized(_ key: String, bundle: Bundle = .main) -> String {
        bundle.localizedString(forKey: key, value: nil, table: rawValue)
    }
}
