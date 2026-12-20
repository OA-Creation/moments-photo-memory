import Foundation
import XCTest

// The Mac and iPhone test targets compile this same source via project.yml.
extension XCTestCase {
    /// Only take ownership of fresh, UUID-named suites. Never sweep Preferences
    /// by prefix, since another test process can be running at the same time.
    func temporaryDefaults(_ name: String, file: StaticString = #filePath, line: UInt = #line) -> UserDefaults? {
        guard UUID(uuidString: String(name.suffix(36))) != nil, !name.contains("/") else {
            XCTFail("Expected a unique test suite name", file: file, line: line)
            return nil
        }
        #if canImport(Darwin)
        let plist = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Preferences/\(name).plist")
        guard !FileManager.default.fileExists(atPath: plist.path) else {
            XCTFail("Refusing to reuse \(name)", file: file, line: line)
            return nil
        }
        #endif
        guard let defaults = UserDefaults(suiteName: name) else { return nil }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
            defaults.synchronize()
            #if canImport(Darwin)
            DefaultsLeakGuard.shared.track(plist)
            do {
                try FileManager.default.removeItem(at: plist)
            } catch CocoaError.fileNoSuchFile {
                // Some domains never reach disk.
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: plist.path), name, file: file, line: line)
            #endif
            XCTAssertTrue(defaults.persistentDomain(forName: name)?.isEmpty ?? true, name, file: file, line: line)
        }
        return defaults
    }
}

#if canImport(Darwin)
/// A later write can recreate an empty plist after a successful teardown.
/// Reap only empty files belonging to this process. A late write with real
/// values is a test failure, as is any plist we could not remove.
private final class DefaultsLeakGuard: NSObject, XCTestObservation {
    static let shared: DefaultsLeakGuard = {
        let guardObject = DefaultsLeakGuard()
        XCTestObservationCenter.shared.addTestObserver(guardObject)
        return guardObject
    }()

    private let lock = NSLock()
    private var files: [URL] = []

    private var lastReset = Date.distantPast

    func track(_ file: URL) {
        lock.withLock {
            files.append(file)
            lastReset = Date()
        }
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        let (tracked, reset) = lock.withLock { (files, lastReset) }
        // On macOS the daemon recreated empty files 4–8 s after a successful
        // synchronize(). Allow one batch to settle, once per bundle, and only
        // for the time remaining since the last reset.
        Thread.sleep(until: reset.addingTimeInterval(10))
        for url in tracked where FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                  let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  values.isEmpty else { continue }
            try? FileManager.default.removeItem(at: url)
        }
        let leftovers = tracked.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !leftovers.isEmpty else { return }
        // The last test has already stopped. A bare XCTFail here is ignored.
        let failure = DefaultsLeakFailure(selector: #selector(DefaultsLeakFailure.reportLeaks))
        failure.names = leftovers.map(\.lastPathComponent)
        failure.run()
    }
}

private final class DefaultsLeakFailure: XCTestCase {
    var names: [String] = []

    @objc func reportLeaks() {
        XCTFail("Test suites survived teardown: \(names.joined(separator: ", "))")
    }
}
#endif

final class TestDefaultsCleanupTests: XCTestCase {
    func testWrittenSuiteIsRemovedAtTeardown() throws {
        let name = "moments.test.cleanup.\(UUID().uuidString)"
        // XCTest runs blocks in reverse order. Check after the helper returns.
        addTeardownBlock {
            XCTAssertNil(UserDefaults.standard.persistentDomain(forName: name)?["value"])
            #if canImport(Darwin)
            let path = NSHomeDirectory() + "/Library/Preferences/\(name).plist"
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
            #endif
        }
        let defaults = try XCTUnwrap(temporaryDefaults(name))
        defaults.set("temporary", forKey: "value")
        XCTAssertEqual(defaults.string(forKey: "value"), "temporary")
    }
}
