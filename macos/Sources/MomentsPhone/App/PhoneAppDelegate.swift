import MomentsCore
import UIKit
import UserNotifications

/// Where the system's calls to the iPhone app arrive. It opens the session
/// as early as a launch allows, also a launch the system makes in the
/// background for iCloud's push or a refresh: the sync engine has to exist
/// by then to take in what came (`CKSyncEngine` asks to be made early in a
/// launch, and registers for iCloud's pushes itself).
@MainActor
final class PhoneAppDelegate: NSObject, UIApplicationDelegate {
    let app: PhoneApp
    /// The test app opens on its self-check when the Mac has asked for one
    /// (Debug builds, `Debug/SelfCheck.swift`); the library stays shut.
    let opensSelfCheck: Bool
    private let notifications: PhoneNotificationDelegate?

    override init() {
        // The photo replica answers the pages on the iPhone from its first
        // release, where the Mac's Release builds keep it off until its own
        // rollout is done (a launch argument still overrides it).
        UserDefaults.standard.register(defaults: [PhotoReplica.defaultsKey: true])
        let launch: PhoneLaunch = .current
        let app = PhoneApp(launch: launch)
        self.app = app
        #if DEBUG
        SelfCheck.prepareFolder()
        opensSelfCheck = SelfCheck.isRequested
        #else
        opensSelfCheck = false
        #endif
        // Set before launching ends, so a tap that launched the app arrives.
        if launch.isUnitTestHost {
            notifications = nil
        } else {
            let delegate = PhoneNotificationDelegate { (link: PageLink) in app.open(link) }
            UNUserNotificationCenter.current().delegate = delegate
            notifications = delegate
        }
        super.init()
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        if !opensSelfCheck {
            Task { await app.start() }
        }
        return true
    }
}
