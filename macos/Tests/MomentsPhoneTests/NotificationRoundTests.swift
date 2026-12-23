import Foundation
import MomentsCore
import SwiftData
import UserNotifications
import XCTest
@testable import MomentsPhone

/// The test app's own notifications for the round on a real phone. In
/// memory; nothing is handed to the notification center.
@MainActor
final class NotificationRoundTests: XCTestCase {
    func testOnlyTheTestAppOnItsOwnLibraryDoesIt() throws {
        let name = "NotificationRoundTests-\(UUID().uuidString)"
        let defaults: UserDefaults = try XCTUnwrap(temporaryDefaults(name))
        let own = PhoneLaunch(library: .own, scenario: nil, link: nil, isUnitTestHost: false)
        let memory = PhoneLaunch(library: .inMemory, scenario: nil, link: nil, isUnitTestHost: false)
        let test = "com.momentsphotomemory.Moments.dev"
        XCTAssertNil(NotificationRound.delay(bundleIdentifier: test, defaults: defaults, launch: own, hasICloud: false))
        defaults.set("60", forKey: NotificationRound.argument)
        XCTAssertEqual(NotificationRound.delay(bundleIdentifier: test, defaults: defaults, launch: own, hasICloud: false), 60)
        XCTAssertNil(NotificationRound.delay(bundleIdentifier: "com.momentsphotomemory.Moments", defaults: defaults, launch: own, hasICloud: false))
        XCTAssertNil(NotificationRound.delay(bundleIdentifier: test, defaults: defaults, launch: memory, hasICloud: false))
        XCTAssertNil(NotificationRound.delay(bundleIdentifier: test, defaults: defaults, launch: own, hasICloud: true))
    }

    func testTheNotificationsLeadToMemoriesThatAreThere() throws {
        let container: ModelContainer = try MomentsPersistence.makeContainer(inMemory: true)
        try NotificationRound.seed(container)
        try NotificationRound.seed(container)
        let memories: [Memory] = try ModelContext(container).fetch(FetchDescriptor<Memory>())
        XCTAssertEqual(memories.count, 2)
        let requests: [UNNotificationRequest] = NotificationRound.requests(after: 60, repliesEnabled: true)
        XCTAssertEqual(requests.map(\.content.body), NotificationRound.texts)
        for (index, request) in requests.enumerated() {
            let id: String = NotificationRound.memoryID(index)
            let memory: Memory = try XCTUnwrap(memories.first { $0.id == id })
            XCTAssertEqual(memory.mediaItem?.trip?.name, "测试篇章")
            XCTAssertEqual(PageLink(notification: request.content.userInfo), .memory(memory.id))
            XCTAssertEqual(request.content.categoryIdentifier, NotificationCategories.reply)
            XCTAssertEqual(NotificationReplyTarget(notification: request.content.userInfo), .memory(id: memory.id))
            XCTAssertNotNil(request.trigger as? UNTimeIntervalNotificationTrigger)
        }
    }
}
