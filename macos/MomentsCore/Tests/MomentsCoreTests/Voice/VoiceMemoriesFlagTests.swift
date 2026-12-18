import Foundation
import XCTest
@testable import MomentsCore

final class VoiceMemoriesFlagTests: XCTestCase {
    func testFlagDefaultsFalseAndSupportsUserDefaultsOverrides() {
        let suiteName = "com.moments.tests.voice-memories-flag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(VoiceMemoriesFlag.defaultsKey, "MomentsVoiceMemories")
        XCTAssertEqual(VoiceMemoriesFlag.launchArgumentKey, "-MomentsVoiceMemories")
        XCTAssertFalse(VoiceMemoriesFlag.defaultEnabled)
        XCTAssertFalse(VoiceMemoriesFlag.isEnabled(in: defaults))

        VoiceMemoriesFlag.setEnabled(true, in: defaults)
        XCTAssertTrue(VoiceMemoriesFlag.isEnabled(in: defaults))

        VoiceMemoriesFlag.setEnabled(false, in: defaults)
        XCTAssertFalse(VoiceMemoriesFlag.isEnabled(in: defaults))

        defaults.set("YES", forKey: VoiceMemoriesFlag.defaultsKey)
        XCTAssertTrue(VoiceMemoriesFlag.isEnabled(in: defaults))

        defaults.set("NO", forKey: VoiceMemoriesFlag.defaultsKey)
        XCTAssertFalse(VoiceMemoriesFlag.isEnabled(in: defaults))

        VoiceMemoriesFlag.setEnabled(nil, in: defaults)
        XCTAssertFalse(VoiceMemoriesFlag.isEnabled(in: defaults))
    }

    func testLaunchArgumentOverrideTakesPrecedenceOverDefaults() {
        let suiteName = "com.moments.tests.voice-memories-flag-args.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNil(VoiceMemoriesFlag.launchArgumentOverride(in: ["Moments"]))
        XCTAssertNil(VoiceMemoriesFlag.launchArgumentOverride(in: ["Moments", "-MomentsVoiceMemories"]))
        XCTAssertNil(VoiceMemoriesFlag.launchArgumentOverride(in: ["Moments", "-MomentsVoiceMemories", "maybe"]))

        // Launch argument enables flag when defaults are unset or false.
        VoiceMemoriesFlag.setEnabled(false, in: defaults)
        XCTAssertTrue(
            VoiceMemoriesFlag.isEnabled(
                in: defaults,
                launchArguments: ["Moments", "-MomentsVoiceMemories", "YES"]
            )
        )

        // Launch argument disables flag even when defaults are true.
        VoiceMemoriesFlag.setEnabled(true, in: defaults)
        XCTAssertFalse(
            VoiceMemoriesFlag.isEnabled(
                in: defaults,
                launchArguments: ["Moments", "-MomentsVoiceMemories", "NO"]
            )
        )

        // Last valid launch argument wins when repeated.
        XCTAssertEqual(
            VoiceMemoriesFlag.launchArgumentOverride(
                in: ["-MomentsVoiceMemories", "NO", "-MomentsVoiceMemories", "true"]
            ),
            true
        )

        // Falls back to defaults when no valid launch argument is present.
        XCTAssertTrue(VoiceMemoriesFlag.isEnabled(in: defaults, launchArguments: ["Moments"]))
    }
}
