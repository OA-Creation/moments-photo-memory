import MomentsCore
import SwiftData
import UIKit
import XCTest
@testable import MomentsPhone

/// Unit tests for Batch 5 Wave 2 PR IT1 (Products #4, #17, #45):
/// - #4: Top-left Settings own-avatar lookup and `person.crop.circle` fallback.
/// - #17: Warm serif `UINavigationBar` large/inline title appearance & Dynamic Type scaling.
/// - #45: Unified iPhone haptic policy (3 active light taps, silent tab switches).
final class PhoneTopBarsIT1Tests: XCTestCase {
    // MARK: - Product #4: Own avatar & fallback

    func testSelfEntryAndAvatarPresentationUseMeAvatarWhenAvailable() {
        let meURL = URL(fileURLWithPath: "/tmp/moments-test-me.jpg")
        let partnerURL = URL(fileURLWithPath: "/tmp/moments-test-partner.jpg")
        let entries: [PhonePeople.Entry] = [
            PhonePeople.Entry(
                id: "person-partner",
                name: "Lina",
                photoCount: 24,
                relation: .kind(.partner),
                avatarFileURL: partnerURL
            ),
            PhonePeople.Entry(
                id: "person-me",
                name: "Alex",
                photoCount: 18,
                relation: .kind(.me),
                avatarFileURL: meURL
            ),
        ]

        XCTAssertEqual(PhonePeople.selfEntry(in: entries)?.id, "person-me")
        XCTAssertEqual(
            PhonePeople.settingsAvatarPresentation(in: entries),
            .avatar(personID: "person-me", url: meURL)
        )
    }

    func testSettingsAvatarFallsBackToSymbolWhenMeHasNoAvatarFile() {
        let entries: [PhonePeople.Entry] = [
            PhonePeople.Entry(
                id: "person-me",
                name: "Alex",
                photoCount: 10,
                relation: .kind(.me),
                avatarFileURL: nil
            ),
            PhonePeople.Entry(
                id: "person-partner",
                name: "Lina",
                photoCount: 15,
                relation: .kind(.partner),
                avatarFileURL: URL(fileURLWithPath: "/tmp/moments-test-partner.jpg")
            ),
        ]

        XCTAssertEqual(PhonePeople.selfEntry(in: entries)?.id, "person-me")
        XCTAssertEqual(
            PhonePeople.settingsAvatarPresentation(in: entries),
            .fallbackSymbol("person.crop.circle")
        )
    }

    func testSettingsAvatarFallsBackToSymbolWhenNoPersonIsMarkedMe() {
        let partnerOnly: [PhonePeople.Entry] = [
            PhonePeople.Entry(
                id: "person-partner",
                name: "Lina",
                photoCount: 15,
                relation: .kind(.partner),
                avatarFileURL: URL(fileURLWithPath: "/tmp/moments-test-partner.jpg")
            ),
        ]

        XCTAssertNil(PhonePeople.selfEntry(in: []))
        XCTAssertEqual(
            PhonePeople.settingsAvatarPresentation(in: []),
            .fallbackSymbol("person.crop.circle")
        )
        XCTAssertNil(PhonePeople.selfEntry(in: partnerOnly))
        XCTAssertEqual(
            PhonePeople.settingsAvatarPresentation(in: partnerOnly),
            .fallbackSymbol("person.crop.circle")
        )
    }

    @MainActor
    func testPhonePeopleSelfAvatarImageDecodesDiskAvatarAndFallsBackWhenMissing() throws {
        let tempDir: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-it1-avatars-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let container = try MomentsPersistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let store = LibraryStore()

        let me = Person(id: "me-1", name: "Alex")
        let partner = Person(id: "partner-1", name: "Lina")
        context.insert(me)
        context.insert(partner)
        let relations = PersonRelations([
            me.id: .kind(.me),
            partner.id: .kind(.partner),
        ])
        let encoded = try XCTUnwrap(LibraryDecisions.encode(relations.stored))
        context.insert(LocalDecision(key: PeopleDecisionKeys.relations, value: encoded))
        try context.save()

        let avatarFiles = PersonAvatarFiles(folder: tempDir)
        let phonePeople = PhonePeople(
            store: store,
            context: context,
            avatars: avatarFiles,
            authorNamesDefaults: nil
        )

        // No avatar file on disk yet -> falls back to nil (UI shows person.crop.circle).
        phonePeople.refresh()
        XCTAssertNil(phonePeople.selfAvatarImage())

        // Write a real tiny PNG for `me` -> selfAvatarImage() decodes non-nil while partner stays nil.
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32))
        let pngData: Data = renderer.pngData { ctx in
            UIColor(Paper.accent).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        try pngData.write(to: avatarFiles.url(personID: me.id))

        phonePeople.refresh()
        XCTAssertNotNil(phonePeople.selfAvatarImage())
        XCTAssertNil(phonePeople.partnerAvatarImage())
    }

    // MARK: - Product #45: Unified haptic policy

    func testHapticPolicyAllowsOnlyThreeMeaningfulEventsAndSilencesTabSwitch() {
        XCTAssertTrue(PhoneHapticPolicy.triggersHaptic(for: .memorySent))
        XCTAssertTrue(PhoneHapticPolicy.triggersHaptic(for: .closeThreshold))
        XCTAssertTrue(PhoneHapticPolicy.triggersHaptic(for: .gridZoomTier))
        XCTAssertFalse(PhoneHapticPolicy.triggersHaptic(for: .tabSwitch))
        XCTAssertEqual(PhoneHapticPolicy.activeEvents.count, 3)
    }

    // MARK: - Product #17: Warm serif large & inline navigation title appearance

    @MainActor
    func testLargeTitleAppearanceAppliesSerifFontsAndScalesWithDynamicType() {
        let standardTraits = UITraitCollection(preferredContentSizeCategory: .large)
        let accessibilityTraits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge)

        let largeStandard: UIFont = PhoneLargeTitleAppearance.largeTitleFont(for: standardTraits)
        let largeAccessible: UIFont = PhoneLargeTitleAppearance.largeTitleFont(for: accessibilityTraits)
        let inlineStandard: UIFont = PhoneLargeTitleAppearance.inlineTitleFont(for: standardTraits)
        let inlineAccessible: UIFont = PhoneLargeTitleAppearance.inlineTitleFont(for: accessibilityTraits)

        XCTAssertGreaterThan(largeStandard.pointSize, inlineStandard.pointSize)
        XCTAssertGreaterThan(largeAccessible.pointSize, largeStandard.pointSize)
        XCTAssertGreaterThan(inlineAccessible.pointSize, inlineStandard.pointSize)

        let navBar = UINavigationBar()
        PhoneLargeTitleAppearance.apply(to: navBar, traits: standardTraits)

        XCTAssertNotNil(navBar.standardAppearance.largeTitleTextAttributes[.font] as? UIFont)
        XCTAssertNotNil(navBar.standardAppearance.titleTextAttributes[.font] as? UIFont)
        XCTAssertNotNil(navBar.scrollEdgeAppearance?.largeTitleTextAttributes[.font] as? UIFont)
        XCTAssertNotNil(navBar.scrollEdgeAppearance?.titleTextAttributes[.font] as? UIFont)
        XCTAssertNotNil(navBar.standardAppearance.largeTitleTextAttributes[.foregroundColor] as? UIColor)
        XCTAssertNil(navBar.scrollEdgeAppearance?.backgroundColor)
    }

    @MainActor
    func testEmbeddedCollectionScrollViewReRegistersOnRemountAfterSwiftUIScrollView() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow = scene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let rootVC = UIViewController()
        let collection = UICollectionView(frame: CGRect(x: 0, y: 0, width: 393, height: 852), collectionViewLayout: UICollectionViewFlowLayout())
        collection.alwaysBounceVertical = true
        rootVC.view.addSubview(collection)
        let nav = UINavigationController(rootViewController: rootVC)
        window.rootViewController = nav
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        nav.view.layoutIfNeeded()
        XCTAssertNotNil(collection.window)
        defer { window.isHidden = true }

        // 1. Initial mount with nil contentScrollView -> registers embedded collection.
        XCTAssertTrue(
            PhoneLargeTitleBarInstallerController.resolvedEmbeddedCollectionScrollView(
                current: nil,
                embeddedCollection: collection,
                in: rootVC.view
            ) === collection
        )

        // 2. Remount after an empty filter/loading SwiftUI ScrollView -> re-registers new collection.
        let previousScrollView = UIScrollView()
        rootVC.setContentScrollView(previousScrollView, for: .top)
        XCTAssertTrue(
            PhoneLargeTitleBarInstallerController.resolvedEmbeddedCollectionScrollView(
                current: rootVC.contentScrollView(for: .top),
                embeddedCollection: collection,
                in: rootVC.view
            ) === collection
        )
        PhoneLargeTitleBarInstallerController.syncRootScrollView(in: nav)
        XCTAssertTrue(rootVC.contentScrollView(for: .top) === collection)

        // 3. Already registered to the same collection -> no-op.
        XCTAssertNil(
            PhoneLargeTitleBarInstallerController.resolvedEmbeddedCollectionScrollView(
                current: rootVC.contentScrollView(for: .top),
                embeddedCollection: collection,
                in: rootVC.view
            )
        )

        // 4. Hidden or detached collection -> ignored.
        collection.isHidden = true
        XCTAssertNil(
            PhoneLargeTitleBarInstallerController.resolvedEmbeddedCollectionScrollView(
                current: nil,
                embeddedCollection: collection,
                in: rootVC.view
            )
        )
    }
}
