// high-risk: carries the library and settings over from the app's earlier identifiers
import Foundation

/// Carries the owner's settings and library over from the placeholder bundle
/// identifiers that builds used before the release identifier was chosen.
///
/// macOS keeps user defaults per bundle identifier, so the first launch under
/// the release identifier would otherwise start without trip covers, manual
/// trip assignments, People decisions, filters or the language choice. The
/// owner's library also lives in the folder the preview build used.
///
/// Nothing here deletes or moves anything: preferences are copied, and the
/// store is opened where it already is.
enum AppIdentityMigration {
    #if DEBUG && os(macOS)
    static let unitTestHostID = "com.momentsphotomemory.Moments.unittests"
    #endif

    /// The preview build the owner used day to day, then the plain
    /// development build. The first domain that holds settings wins.
    static let legacyDomains = [
        "org.example.Moments.peoplepreview",
        "org.example.Moments"
    ]

    /// Set once the import has run (to the domain copied from, or "" when no
    /// earlier build left settings), so it never runs twice.
    static let importedFromKey = "MomentsAppIdentity.importedPreferencesFrom"
    /// The store folder chosen on the first launch under this identifier.
    static let storeFolderKey = "MomentsAppIdentity.storeFolderName"

    static let storeFolderName = "Moments"
    static let previewStoreFolderName = "Moments People Preview"

    /// Builds that still carry a placeholder identifier (CI, tests, older
    /// local builds) keep their old behaviour.
    static func isPlaceholder(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return true }
        return bundleIdentifier.hasPrefix("org.example.")
    }

    /// UI tests and the unit-test host never import or record anything in
    /// the real defaults.
    static var isTestProcess: Bool {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("-MomentsUITesting")
            || arguments.contains("-MomentsUITestStoreDirectory")
            || UnitTestHostDelegate.isUnitTestHost
        #else
        return false
        #endif
    }

    /// Runs once per Mac, before anything reads user defaults. It must stay
    /// the first call in `MomentsApp.init`, ahead of `AppLanguage.atLaunch`.
    @MainActor
    static func runAtLaunch() {
        if isTestProcess { return }
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return }
        importLegacyPreferences(
            into: .standard,
            ownDomain: bundleIdentifier,
            readDomain: { UserDefaults.standard.persistentDomain(forName: $0) }
        )
    }

    /// Copies every key of the first legacy domain that has any into
    /// `defaults`, never overwriting a key this build already wrote.
    /// Returns the domain copied from, or nil when nothing ran.
    @discardableResult
    static func importLegacyPreferences(
        into defaults: UserDefaults,
        ownDomain: String,
        readDomain: (String) -> [String: Any]?
    ) -> String? {
        #if DEBUG && os(macOS)
        guard ownDomain != unitTestHostID else { return nil }
        #endif
        guard !isPlaceholder(ownDomain) else { return nil }
        let own = defaults.persistentDomain(forName: ownDomain) ?? [:]
        guard own[importedFromKey] == nil else { return nil }

        var source = ""
        for domain in legacyDomains where domain != ownDomain {
            guard let values = readDomain(domain), !values.isEmpty else { continue }
            for (key, value) in values where own[key] == nil {
                defaults.set(value, forKey: key)
            }
            source = domain
            break
        }
        defaults.set(source, forKey: importedFromKey)
        return source
    }

    /// The folder under Application Support that holds `Moments.store`.
    ///
    /// - The preview build keeps its own folder.
    /// - Placeholder builds use `Moments`.
    /// - The release build decides once: it adopts the preview build's
    ///   library when one exists (that is the owner's real library), and
    ///   otherwise uses `Moments`. The choice is remembered (unless
    ///   `record` is false) so that a library made later in the other
    ///   folder never takes over.
    /// - A recorded name is honoured as long as it is a plain folder name,
    ///   so a side-by-side test build can be pointed at its own empty
    ///   library with `defaults write <id> MomentsAppIdentity.storeFolderName`.
    static func storeFolderName(
        bundleIdentifier: String?,
        defaults: UserDefaults,
        record: Bool = true,
        storeExists: (String) -> Bool
    ) -> String {
        #if DEBUG && os(macOS)
        // Path-only tests ask for the default folder. Never probe even the
        // existence of the owner's preview library or consult its settings.
        if bundleIdentifier == unitTestHostID { return "Moments Unit Tests" }
        #endif
        if bundleIdentifier?.hasSuffix(".peoplepreview") == true {
            return previewStoreFolderName
        }
        if isPlaceholder(bundleIdentifier) {
            return storeFolderName
        }
        if let recorded = defaults.string(forKey: storeFolderKey),
           isPlainFolderName(recorded) {
            return recorded
        }
        let chosen = storeExists(previewStoreFolderName) ? previewStoreFolderName : storeFolderName
        if record {
            defaults.set(chosen, forKey: storeFolderKey)
        }
        return chosen
    }

    /// The folder under Application Support for the app's other files
    /// (thumbnails, analysis results, the geocode caches, the trip correction
    /// log), given the store folder's name.
    ///
    /// Every build used to write them to `Moments`, whatever its store folder.
    /// The release build and the preview build keep doing so, so nothing they
    /// wrote moves and nothing is lost. A side-by-side build with a store
    /// folder of its own (such as a sharing test build) keeps these files in
    /// that folder instead, so it no longer reads or writes the release
    /// build's.
    static func dataFolderName(forStoreFolder storeFolder: String) -> String {
        if storeFolder == storeFolderName || storeFolder == previewStoreFolderName {
            return storeFolderName
        }
        return storeFolder
    }

    /// One path component under Application Support: not empty, no slash,
    /// not `.` or `..`, and no leading dot (which would hide the folder).
    static func isPlainFolderName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == name else { return false }
        guard !name.contains("/"), !name.contains(":"), !name.hasPrefix(".") else { return false }
        return true
    }
}

extension MomentsPersistence {
    /// This build's folder for files that are not the store: see
    /// ``AppIdentityMigration/dataFolderName(forStoreFolder:)``. Worked out
    /// once per launch. It creates no file or folder; like opening the store,
    /// it may record the store-folder choice on a first launch.
    static let appDataFolder: URL = defaultAppDataFolder()

    static func defaultAppDataFolder(
        applicationSupportDirectory: URL = URL.applicationSupportDirectory,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        defaults: UserDefaults = .standard
    ) -> URL {
        let storeFolder = defaultStoreFolder(
            applicationSupportDirectory: applicationSupportDirectory,
            bundleIdentifier: bundleIdentifier,
            defaults: defaults
        )
        let name = AppIdentityMigration.dataFolderName(forStoreFolder: storeFolder.lastPathComponent)
        return applicationSupportDirectory.appending(path: name, directoryHint: .isDirectory)
    }
}
