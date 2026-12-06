import MomentsCore
import SwiftUI
import UserNotifications

/// The iPhone app. It shares everything below the pages with the Mac app
/// (`MomentsCore` and the files listed in `macos/ios-shared-sources.txt`);
/// only the pages in `macos/Sources/MomentsPhone` are its own. At launch it
/// opens one session (`PhoneSession`): the person's library, or in Debug
/// builds a synthetic state (`PhoneLaunch`).
@main
struct MomentsPhoneApp: App {
    @State private var app: PhoneApp
    private let notifications: PhoneNotificationDelegate?
    #if DEBUG
    /// The test app opens on its self-check when the Mac has asked for one
    /// (`Debug/SelfCheck.swift`).
    private let selfCheck: Bool = {
        SelfCheck.prepareFolder()
        return SelfCheck.isRequested
    }()
    #endif

    init() {
        // The photo replica answers the pages on the iPhone from its first
        // release, where the Mac's Release builds keep it off until its own
        // rollout is done (`PhotoReplica.isEnabled` reads this key; a
        // launch argument still overrides it).
        UserDefaults.standard.register(defaults: [PhoneLaunch.replicaKey: true])
        let launch: PhoneLaunch = .current
        let app = PhoneApp(launch: launch)
        _app = State(initialValue: app)
        if launch.isUnitTestHost {
            notifications = nil
        } else {
            let delegate = PhoneNotificationDelegate { (link: PageLink) in app.open(link) }
            UNUserNotificationCenter.current().delegate = delegate
            notifications = delegate
        }
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if selfCheck {
                SelfCheckView()
            } else {
                root
            }
            #else
            root
            #endif
        }
    }

    /// The app's pages, once the session has opened.
    private var root: some View {
        PhoneRootView(app: app)
            .task { await app.start() }
    }
}
