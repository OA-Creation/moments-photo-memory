import MomentsCore
import SwiftUI

/// The iPhone app. It shares everything below the pages with the Mac app
/// (`MomentsCore` and the files listed in `macos/ios-shared-sources.txt`);
/// only the pages in `macos/Sources/MomentsPhone` are its own. At launch it
/// opens one session (`PhoneSession`): the person's library, or in Debug
/// builds a synthetic state (`PhoneLaunch`). The system's calls arrive in
/// `PhoneAppDelegate`.
@main
struct MomentsPhoneApp: App {
    @UIApplicationDelegateAdaptor private var delegate: PhoneAppDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        let app: PhoneApp = delegate.app
        WindowGroup {
            #if DEBUG
            if delegate.opensSelfCheck {
                SelfCheckView()
            } else {
                root
            }
            #else
            root
            #endif
        }
        // Leaving for the background books the next refresh.
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase == .background { PhoneBackground.bookRefresh() }
        }
        .backgroundTask(.appRefresh(PhoneBackground.refreshIdentifier)) {
            await app.refreshInBackground()
        }
    }

    /// The app's pages, once the session has opened (the delegate starts
    /// it; this waits for the same opening).
    private var root: some View {
        PhoneRootView(app: delegate.app)
            .task { await delegate.app.start() }
    }
}
