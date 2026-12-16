import CloudKit
import MomentsCore
import UIKit
import UserNotifications

/// A CloudKit share invitation delivered by UIKit: either on cold launch
/// (`UIScene.ConnectionOptions.cloudKitShareMetadata`) or while running
/// (`UIWindowSceneDelegate.windowScene(_:userDidAcceptCloudKitShareWith:)`).
enum ShareInvitation {
    case cloudKit(CKShare.Metadata)
    #if DEBUG
    /// Stand-in for unit tests; never handed to CloudKit.
    case synthetic(String)
    #endif
}

/// Receives CloudKit share invitations for each connected scene and hands
/// them to `PhoneApp`, which holds them until the session and iCloud account
/// are ready and then calls `SharingController.accept`.
@MainActor
final class PhoneSceneDelegate: NSObject, UIWindowSceneDelegate {
    /// The live app wired when `PhoneAppDelegate` connects a scene.
    static weak var target: PhoneApp?
    #if DEBUG
    /// Counts scenes UIKit connected through this delegate, so tests can
    /// verify the scene-delegate wiring at launch.
    private(set) static var connectedScenesCount: Int = 0
    #endif
    private let deliver: (@MainActor (ShareInvitation) -> Void)?

    override init() {
        deliver = nil
        super.init()
    }

    init(onInvitation: @escaping @MainActor (ShareInvitation) -> Void) {
        deliver = onInvitation
        super.init()
    }

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        #if DEBUG
        Self.connectedScenesCount += 1
        #endif
        if let metadata = connectionOptions.cloudKitShareMetadata {
            receive(.cloudKit(metadata))
        }
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata
    ) {
        receive(.cloudKit(cloudKitShareMetadata))
    }

    func receive(_ invitation: ShareInvitation) {
        if let deliver {
            deliver(invitation)
        } else {
            Self.target?.acceptInvitation(invitation)
        }
    }
}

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
    /// The test app opens on the design showcase when launched with
    /// `-MomentsPhoneShowcase` (Debug builds, `Debug/PhoneShowcase.swift`);
    /// the library stays shut.
    let opensShowcase: Bool
    private let notifications: PhoneNotificationDelegate?
    /// Keeps a launch the system made in the background awake while the
    /// session opens and one sync pass runs.
    private var launchHold: UIBackgroundTaskIdentifier = .invalid
    private var launchWork: Task<Void, Never>?

    override init() {
        // The photo replica is on by default on both the Mac and the iPhone
        // (registered here too so iPhone launch tests observe it directly; a
        // launch argument still overrides it).
        UserDefaults.standard.register(defaults: [PhotoReplica.defaultsKey: true])
        let launch: PhoneLaunch = .current
        let app = PhoneApp(launch: launch)
        self.app = app
        #if DEBUG
        SelfCheck.prepareFolder()
        opensSelfCheck = SelfCheck.isRequested
        opensShowcase = !opensSelfCheck && PhoneShowcase.isRequested
        #else
        opensSelfCheck = false
        opensShowcase = false
        #endif
        // Set before launching ends, so a tap that launched the app arrives.
        if Self.shouldStartMainThreadTurns(
            isUnitTestHost: launch.isUnitTestHost,
            opensSelfCheck: opensSelfCheck,
            opensShowcase: opensShowcase
        ) {
            MainThreadTurns.start()
        }
        if launch.isUnitTestHost {
            notifications = nil
        } else {
            let delegate = PhoneNotificationDelegate { (link: PageLink) in app.open(link) }
            UNUserNotificationCenter.current().delegate = delegate
            notifications = delegate
        }
        super.init()
    }

    /// Whether a launch should install the shared `MainThreadTurns` budget
    /// observer on iPhone (mirrors `MomentsApp.init()` on Mac).
    static func shouldStartMainThreadTurns(
        isUnitTestHost: Bool,
        opensSelfCheck: Bool,
        opensShowcase: Bool
    ) -> Bool {
        !isUnitTestHost && !opensSelfCheck && !opensShowcase
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        guard !opensSelfCheck, !opensShowcase else { return true }
        openHoldingOn(application)
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        PhoneSceneDelegate.target = opensSelfCheck || opensShowcase ? nil : app
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = PhoneSceneDelegate.self
        return configuration
    }

    /// Opens the session and takes in one sync pass, with time asked of the
    /// system for it: a launch for iCloud's push or a refresh has no page on
    /// show to keep it running. A scene-based app cannot tell that launch
    /// from one the person made (both read as in the background here), so
    /// every launch does this; the time goes back as soon as the pass is
    /// done or the system wants it.
    private func openHoldingOn(_ application: UIApplication) {
        // The delegate lives as long as the app, so it is held strongly:
        // the time asked for is always given back.
        launchHold = application.beginBackgroundTask(withName: "Moments opening") {
            MainActor.assumeIsolated { self.endLaunchHold(application, cancelling: true) }
        }
        let app: PhoneApp = app
        launchWork = Task {
            await app.start()
            await app.session?.syncOnce(within: PhoneBackground.refreshBudget)
            self.endLaunchHold(application, cancelling: false)
        }
    }

    private func endLaunchHold(_ application: UIApplication, cancelling: Bool) {
        if cancelling { launchWork?.cancel() }
        launchWork = nil
        guard launchHold != .invalid else { return }
        application.endBackgroundTask(launchHold)
        launchHold = .invalid
    }
}
