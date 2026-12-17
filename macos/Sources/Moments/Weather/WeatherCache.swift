// not-high-risk: rebuildable permanent local weather cache beside the library store; lost entries refetch on demand from Apple WeatherKit
import Foundation
import MomentsCore

/// Permanent local cache of historical daily weather keyed by `(dayKey, ~10 km grid)`.
///
/// Stored beside the library in `<storeFolder>/WeatherCache/day-weather.json`,
/// excluded from system/device backups, and kept zero-schema (no SwiftData or
/// CloudKit changes). Cache hits return synchronously from memory so historical
/// days are never refetched.
final class WeatherCache: @unchecked Sendable {
    static let shared = WeatherCache()
    static let folderName = "WeatherCache"
    static let cacheFileName = "day-weather.json"

    let directoryURL: URL
    private let lock = NSLock()
    /// Serializes disk writes and `clearAll()` without blocking memory reads.
    private let ioLock = NSLock()
    private var entries: [String: DayWeatherSnapshot] = [:]

    var fileURL: URL {
        directoryURL.appending(path: Self.cacheFileName)
    }

    static func directoryURL(storeFolder: URL = MomentsPersistence.defaultStoreFolder()) -> URL {
        storeFolder.appending(path: folderName, directoryHint: .isDirectory)
    }

    static func liveDirectoryURL() -> URL {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let flagIndex = args.firstIndex(of: "-MomentsUITestStoreDirectory"),
           args.indices.contains(flagIndex + 1)
        {
            let testFolder = URL(fileURLWithPath: args[flagIndex + 1], isDirectory: true)
            return directoryURL(storeFolder: testFolder)
        }
        if TestDataIsolationGuard.isTestProcess {
            return TestDataIsolationGuard.testTempURL("Moments-TestWeatherCache")
        }
        #endif
        return directoryURL(storeFolder: MomentsPersistence.defaultStoreFolder())
    }

    init(directoryURL: URL = WeatherCache.liveDirectoryURL()) {
        self.directoryURL = directoryURL
        loadFromDiskLocked()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func snapshot(for key: WeatherQueryKey) -> DayWeatherSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key.storageKey]
    }

    func store(_ snapshot: DayWeatherSnapshot) {
        lock.lock()
        entries[snapshot.key.storageKey] = snapshot
        lock.unlock()

        ioLock.lock()
        defer { ioLock.unlock() }
        lock.lock()
        let latest = entries
        lock.unlock()
        persist(latest)
    }

    func clearAll() {
        ioLock.lock()
        defer { ioLock.unlock() }
        lock.lock()
        entries.removeAll()
        lock.unlock()
        TestDataIsolationGuard.assertSafeFileURL(fileURL, purpose: "WeatherCache")
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func loadFromDiskLocked() {
        TestDataIsolationGuard.assertSafeFileURL(directoryURL, purpose: "WeatherCache")
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            entries = try decoder.decode([String: DayWeatherSnapshot].self, from: data)
        } catch {
            MomentsLog.error(.app, "weather-cache-read-failed", error: error)
            entries = [:]
        }
    }

    private func persist(_ snapshotMap: [String: DayWeatherSnapshot]) {
        TestDataIsolationGuard.assertSafeFileURL(directoryURL, purpose: "WeatherCache")
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            var dirValues = URLResourceValues()
            dirValues.isExcludedFromBackup = true
            var mutableDir = directoryURL
            try? mutableDir.setResourceValues(dirValues)

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshotMap)
            try data.write(to: fileURL, options: .atomic)

            var fileValues = URLResourceValues()
            fileValues.isExcludedFromBackup = true
            var mutableFile = fileURL
            try? mutableFile.setResourceValues(fileValues)
        } catch {
            MomentsLog.error(.app, "weather-cache-write-failed", error: error)
        }
    }
}
