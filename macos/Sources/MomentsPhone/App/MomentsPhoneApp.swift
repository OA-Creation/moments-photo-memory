import SwiftUI

/// The iPhone app. It shares everything below the screens with the Mac app
/// (`MomentsCore` and the files listed in `macos/ios-shared-sources.txt`);
/// only the screens in `macos/Sources/MomentsPhone` are its own.
@main
struct MomentsPhoneApp: App {
    #if DEBUG
    /// The test app opens on its self-check when the Mac has asked for one
    /// (`Debug/SelfCheck.swift`).
    private let selfCheck: Bool = {
        SelfCheck.prepareFolder()
        return SelfCheck.isRequested
    }()
    #endif

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if selfCheck {
                SelfCheckView()
            } else {
                PhoneRootView()
            }
            #else
            PhoneRootView()
            #endif
        }
    }
}
