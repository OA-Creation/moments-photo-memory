import Foundation
import MomentsCore

/// What this launch opens: the person's own library, or (Debug builds) an
/// in-memory library in one of the synthetic states, and a link to open
/// once the pages are up.
struct PhoneLaunch: Equatable {
    enum Library: Equatable {
        /// The library on this phone (`PhoneLibrary`).
        case own
        /// A library in memory: tests and demo states never touch the
        /// phone's own library, its settings or iCloud.
        case inMemory
    }

    var library: Library
    /// The synthetic state an in-memory library starts in; nil for an empty
    /// one (the unit-test host).
    var scenario: DemoScenario?
    /// Opened once the pages are up, as a tap on a notification would.
    var link: PageLink?
    /// This process hosts unit tests: it opens nothing, and each test
    /// builds the library it needs.
    var isUnitTestHost: Bool

    /// The setting `PhotoReplica.isEnabled` reads.
    static let replicaKey = "MomentsPhotoReplica"

    static var current: PhoneLaunch {
        reading(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment)
    }

    /// `-MomentsUITesting` (UI tests) starts in `threeChapters` unless
    /// `-MomentsPhoneScenario <name>` names another state; the scenario on
    /// its own does too. Release builds always open the own library.
    static func reading(arguments: [String], environment: [String: String]) -> PhoneLaunch {
        #if DEBUG
        let uiTesting: Bool = arguments.contains("-MomentsUITesting")
        if environment["XCTestConfigurationFilePath"] != nil, !uiTesting {
            return PhoneLaunch(library: .inMemory, scenario: nil, link: nil, isUnitTestHost: true)
        }
        let scenario: DemoScenario? = DemoScenario.requested(in: arguments)
        let link: PageLink? = PageLink.requested(in: arguments)
        if uiTesting || scenario != nil {
            return PhoneLaunch(library: .inMemory, scenario: scenario ?? .threeChapters, link: link, isUnitTestHost: false)
        }
        return PhoneLaunch(library: .own, scenario: nil, link: link, isUnitTestHost: false)
        #else
        return PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: false)
        #endif
    }
}
