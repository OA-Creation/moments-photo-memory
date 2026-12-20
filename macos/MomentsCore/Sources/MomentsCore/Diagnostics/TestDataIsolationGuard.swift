import Foundation
#if canImport(ObjectiveC)
import ObjectiveC
#endif

/// Guards against test runs accessing real user data (Application Support,
/// App/Group containers, caches, production UserDefaults, or production
/// Keychain services). Active in DEBUG builds only.
public enum TestDataIsolationGuard {
    public static let testLaunchArguments: Set<String> = [
        "-MomentsTesting", "-MomentsUITesting", "-MomentsUITestStoreDirectory", "-MomentsPhoneScenario", "-MomentsPhoneShowcase",
    ]
    public static let productionDefaultsSuites: Set<String> = [
        "com.momentsphotomemory.Moments", "com.momentsphotomemory.Moments.dev",
        "group.com.momentsphotomemory.Moments", "group.com.momentsphotomemory.Moments.dev",
        "org.example.Moments", "org.example.Moments.peoplepreview",
    ]
    public static let productionKeychainServices: Set<String> = [
        "Moments AI", "Moments OwnZone", "Moments Film",
    ]

    public static var isTestProcess: Bool {
        #if DEBUG
        let process = ProcessInfo.processInfo
        #if canImport(ObjectiveC)
        let hasXCTest = NSClassFromString("XCTestCase") != nil
        #else
        let hasXCTest = false
        #endif
        return isTestProcess(arguments: process.arguments, environment: process.environment, hasXCTestClass: hasXCTest)
        #else
        return false
        #endif
    }

    public static func isTestProcess(arguments: [String], environment: [String: String], hasXCTestClass: Bool = false) -> Bool {
        let isXCTestBinary = arguments.first.map {
            $0.hasSuffix(".xctest") || $0.hasSuffix("/xctest") || $0.hasSuffix("/swiftpm-testing-helper")
        } == true
        return hasXCTestClass || isXCTestBinary || environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || arguments.contains { testLaunchArguments.contains($0) }
    }

    /// Process-scoped temporary path for isolating singleton stores during tests.
    public static func testTempURL(_ name: String, isDirectory: Bool = true) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: isDirectory)
    }

    public static func isRealUserDataURL(
        _ url: URL,
        applicationSupportDirectory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
        cachesDirectory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) -> Bool {
        let candidate = normalizedPath(url)
        if isInside(candidate, directory: normalizedPath(temporaryDirectory))
            || isInside(candidate, directory: "/tmp") || isInside(candidate, directory: "/private/tmp") {
            return false
        }
        let appSupport = applicationSupportDirectory ?? homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
        if isInside(candidate, directory: normalizedPath(appSupport)) {
            return true
        }
        let caches = normalizedPath(cachesDirectory ?? homeDirectory.appendingPathComponent("Library/Caches", isDirectory: true))
        if isInside(candidate, directory: caches) {
            let suffix = candidate.dropFirst(caches.count).lowercased()
            if suffix.contains("boundpersonprototypes") || suffix.contains("chapterfilms") || suffix.contains("com.momentsphotomemory.moments") {
                return true
            }
        }
        let home = normalizedPath(homeDirectory)
        let containers = home + "/Library/Containers"
        if isInside(candidate, directory: containers) {
            let suffix = candidate.dropFirst(containers.count)
            let containerID = suffix.drop(while: { $0 == "/" }).prefix(while: { $0 != "/" }).lowercased()
            let isTestRunnerContainer = containerID.count > ".xctrunner".count && containerID.hasSuffix(".xctrunner")
            if !isTestRunnerContainer && suffix.lowercased().contains("moments") {
                return true
            }
        }
        let groupContainers = home + "/Library/Group Containers"
        if isInside(candidate, directory: groupContainers), candidate.dropFirst(groupContainers.count).lowercased().contains("moments") {
            return true
        }
        return isInside(candidate, directory: "/Users/Shared/MomentsLab")
    }

    public static func isRealUserDefaults(_ defaults: UserDefaults, suiteName: String? = nil) -> Bool {
        defaults === UserDefaults.standard || suiteName.map { productionDefaultsSuites.contains($0) } == true
    }

    public static func isRealKeychainService(_ service: String) -> Bool {
        service.isEmpty || productionKeychainServices.contains(service)
    }

    public static func assertSafeFileURL(_ url: URL, purpose: String, file: StaticString = #fileID, line: UInt = #line) {
        #if DEBUG
        guard isTestProcess, isRealUserDataURL(url) else { return }
        fail("Test data isolation violation (\(purpose)): real user data directory accessed in test process.", file: file, line: line)
        #endif
    }

    public static func assertSafeUserDefaults(_ defaults: UserDefaults, suiteName: String? = nil, purpose: String, file: StaticString = #fileID, line: UInt = #line) {
        #if DEBUG
        guard isTestProcess, isRealUserDefaults(defaults, suiteName: suiteName) else { return }
        fail("Test data isolation violation (\(purpose)): real UserDefaults domain accessed in test process.", file: file, line: line)
        #endif
    }

    public static func assertSafeKeychainService(_ service: String, purpose: String, file: StaticString = #fileID, line: UInt = #line) {
        #if DEBUG
        guard isTestProcess, isRealKeychainService(service) else { return }
        fail("Test data isolation violation (\(purpose)): production Keychain service '\(service)' accessed in test process.", file: file, line: line)
        #endif
    }

    #if DEBUG
    private static let hookLock = NSLock()
    private nonisolated(unsafe) static var customFailureHandler: ((String, StaticString, UInt) -> Void)?

    public static func withFailureHandler(_ handler: @escaping (String, StaticString, UInt) -> Void, perform body: () throws -> Void) rethrows {
        hookLock.lock(); let previous = customFailureHandler; customFailureHandler = handler; hookLock.unlock()
        defer { hookLock.lock(); customFailureHandler = previous; hookLock.unlock() }
        try body()
    }

    private static func fail(_ message: String, file: StaticString, line: UInt) {
        hookLock.lock(); let handler = customFailureHandler; hookLock.unlock()
        if let handler { handler(message, file, line) } else { preconditionFailure(message, file: file, line: line) }
    }
    #endif

    private static func normalizedPath(_ url: URL) -> String {
        let raw = url.standardizedFileURL.resolvingSymlinksInPath().path
        return raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    private static func isInside(_ candidate: String, directory: String) -> Bool {
        let dir = directory.count > 1 && directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        return candidate == dir || candidate.hasPrefix(dir + "/")
    }
}
