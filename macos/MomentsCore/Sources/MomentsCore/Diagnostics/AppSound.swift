#if canImport(AVFoundation)
import AVFoundation
#endif

/// Whether the app may be heard. A test run makes no sound: it runs on the
/// owner's Mac at any hour, and its players run at volume 0 instead of being
/// left out, so tests still see them play. Release builds are always heard.
public enum AppSound {
    public static let isSilenced: Bool = TestDataIsolationGuard.isTestProcess

    /// The volume to play at: 0 in a test run.
    public static func volume(_ wanted: Float, silenced: Bool = isSilenced) -> Float {
        silenced ? 0 : wanted
    }
}

#if canImport(AVFoundation)
extension AVPlayer {
    /// Every player the apps open with sound goes through here.
    @MainActor
    public func silencedInTests() -> Self {
        if AppSound.isSilenced { volume = 0 }
        return self
    }
}
#endif
