import Foundation
import XCTest
@testable import MomentsCore

/// Random orders of steps on three devices of the owner, without and with a
/// friend whose app writes whatever it likes. Every device's clock is wrong,
/// by up to days. What may be shown is judged from the order of the steps,
/// never from a time. First written by a reviewer.
final class ChapterRandomTests: XCTestCase {
    private typealias R = ChapterRecords

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private enum Step: CaseIterable {
        case add, takeOut, moveOut, moveBack, trash, purge
        case write, seal, deleteWords, writeOnChapter, deleteOnChapter
        case rename, deleteChapter, mergeAway, putChapterBack, stop
        case suspend, suspendAgain, suspendOnceMore
        case toggleSending, toggleReading, toggleOnline, loseAnswer, stopMidway, pass, passAgain, passOnceMore
    }

    private enum FriendStep: CaseIterable {
        case changePhoto, changeMark, deletePhoto, deletePicture, changeWords, deleteWords, foreignType
        case changeTitle, deleteTitle, foreignTitle
    }

    /// What the person did, in the order they did it.
    private final class Truth: @unchecked Sendable {
        var isAdded = false
        var isStopped = false
        var wasDeleted = false
        var wasMerged = false
        var lostAnAnswer = false
    }

    private func t(_ minute: Double) -> Date { Date(timeIntervalSince1970: 1_000_000 + minute * 60) }
    private func put(_ device: ChapterDevice, _ record: SyncRecord) { device.library[record.key] = record }

    private func pass(_ device: ChapterDevice, at minute: Double) async throws -> ChapterShareWriter.Report {
        let now = t(minute)
        let report = try await device.writer.pass(now: { now })
        return try XCTUnwrap(report)
    }

    func testThreeDevicesOfTheOwner() async throws { try await run(rounds: 1000, seed: 5, withFriend: false) }
    func testThreeDevicesAndAChangedFriendsApp() async throws { try await run(rounds: 1000, seed: 77, withFriend: true) }

    private let trip = SyncRecordKey(.trip, "A")
    private let photo = SyncRecordKey(.mediaItem, "p")
    private let words = SyncRecordKey(.memory, "w")
    private let chapterWords = SyncRecordKey(.collectionMemory, "c")

    private func run(rounds: Int, seed: UInt64, withFriend: Bool) async throws {
        var generator = Seeded(state: seed)
        var shownAtTheEnd = 0, endedChapters = 0
        for round in 0..<rounds {
            let server = ChapterServer(), own = ChapterOwnZone()
            let devices = (0..<3).map { _ in ChapterDevice(server, own) }
            put(devices[0], R.trip("A", at: t(0)))
            put(devices[0], R.trip("B", at: t(0)))
            put(devices[0], R.photo("p", trip: "A", at: t(0)))
            put(devices[0], R.words("w", "v0", photo: "p", at: t(0)))
            let truth = Truth()
            truth.isAdded = round % 3 != 0
            let zone = try await devices[0].writer.start(chapterID: "A", name: "Trip", photoIDs: truth.isAdded ? ["p"] : [], at: t(0.5))
            for device in devices.dropLast() { _ = try await pass(device, at: 0.6) }
            // Now and then one device knows the library and never saw the zone.
            if Bool.random(using: &generator) { _ = try await pass(devices[2], at: 0.6) } else { own.sync(devices[2]) }
            let photoName = ChapterZone.recordName(.mediaItem, "p", in: zone)
            let clocks = devices.map { _ in [0, 0.5, -2, 4000, -4000, 9000].randomElement(using: &generator)! }
            var log = "round \(round), clocks \(clocks):"
            // Whoever deletes the mark of a photo taken out lets an older add in.
            var friendDeletedPhoto = false
            for index in 1...Int.random(in: 2...9, using: &generator) {
                if withFriend, Int.random(in: 0..<4, using: &generator) == 0 {
                    let step = FriendStep.allCases.randomElement(using: &generator)!
                    log += " friend.\(step)"
                    friend(step, server: server, zone: zone)
                    if step == .deletePhoto || step == .foreignType { friendDeletedPhoto = true }
                    continue
                }
                let number = Int.random(in: 0..<3, using: &generator)
                let step = Step.allCases.randomElement(using: &generator)!
                log += " \(step)\(number)"
                // These end the chapter, so not in every round.
                let mayEnd = round % 3 == 1
                if [.deleteChapter, .mergeAway, .stop].contains(step), !mayEnd { continue }
                if [.suspend, .suspendAgain, .suspendOnceMore].contains(step) {
                    // Before one of its writes the device stands still, while
                    // another one does something and makes a whole pass.
                    let device = devices[number], other = (number + Int.random(in: 1...2, using: &generator)) % 3
                    let ways: [Step] = [.add, .takeOut, .moveOut, .trash, .purge, .write, .seal, .deleteWords, .deleteOnChapter, .rename] + (mayEnd ? [.deleteChapter, .mergeAway, .stop] : [])
                    let way = ways.randomElement(using: &generator)!
                    device.savesBeforePause = Int.random(in: 0...2, using: &generator)
                    log += "(\(way)\(other) before write \(device.savesBeforePause))"
                    let text = log
                    device.meanwhile[.save] = {
                        try await self.take(way, on: devices[other], clock: clocks[other], index: index + 100, zone: zone, truth: truth, log: text)
                        _ = try? await self.pass(devices[other], at: Double(index) + clocks[other])
                    }
                    _ = try? await pass(device, at: Double(index) + clocks[number])
                    device.meanwhile = [:]
                    device.savesBeforePause = 0
                    continue
                }
                try await take(step, on: devices[number], clock: clocks[number], index: index, zone: zone, truth: truth, log: log)
                for case .save(_, _, let fields, _, _) in server.everySave {
                    let text = fields["text"]?.stringValue ?? ""
                    XCTAssertFalse(text.hasPrefix("sealed") || text == "a friend's", log)
                }
            }
            for device in devices {
                device.sendsOwnZone = true
                device.readsOwnZone = true
                device.isOnline = true
            }
            for minute in 20..<24 {
                for device in devices {
                    let report = try await pass(device, at: Double(minute))
                    XCTAssertEqual(report.failed, [], log)
                }
            }
            let library = devices[0].library
            // A name that was replaced never comes back.
            var titles: [String] = []
            for case .save(_, .trip, let fields, _, _) in server.everySave where titles.last != fields["name"]?.stringValue { titles.append(fields["name"]!.stringValue!) }
            if !truth.lostAnAnswer { XCTAssertEqual(Set(titles).count, titles.count, log) }
            if truth.wasMerged, library[trip] == nil, !truth.isStopped {
                // Only a deletion by hand may end it; otherwise everyone asks.
                XCTAssertTrue(truth.wasDeleted || server.names == [zone], log)
                for device in devices where server.names == [zone] {
                    let report = try await pass(device, at: 30)
                    XCTAssertEqual(report.missing, [zone], log)
                }
                continue
            }
            if truth.isStopped || library[trip] == nil {
                XCTAssertEqual(server.names, [], log)
                endedChapters += 1
                continue
            }
            XCTAssertTrue(truth.wasDeleted || server.names == [zone], log)
            guard server.names == [zone] else { continue }
            var shown = server.shown(in: zone)
            let isShown = shown.remove(photoName) != nil
            if isShown {
                shownAtTheEnd += 1
                XCTAssertTrue((truth.isAdded || friendDeletedPhoto) && isInChapter(library), log)
            }
            var expected = Set<String>()
            if isShown, let mine = library[words], mine.fields["sealedUntilBothWritten"] == nil { expected.insert(mine.string("text")!) }
            if let mine = library[chapterWords] { expected.insert(mine.string("text")!) }
            XCTAssertEqual(shown, expected, log)
            let sent = server.everySave.count
            for device in devices {
                let waiting = try await device.writer.waiting(in: zone)
                XCTAssertEqual(waiting, [], log)
                _ = try await pass(device, at: 30)
            }
            XCTAssertEqual(server.everySave.count, sent, "nothing to do, nothing sent: \(log)")
        }
        XCTAssertGreaterThan(shownAtTheEnd, rounds / 10, "the test must also see photos that stay")
        XCTAssertGreaterThan(endedChapters, rounds / 20, "and chapters that end")
    }

    private func isInChapter(_ library: [SyncRecordKey: SyncRecord]) -> Bool {
        library[trip] != nil && library[photo]?.string("tripID") == "A" && library[photo]?.fields["deletedAt"] == nil
    }

    private func take(_ step: Step, on device: ChapterDevice, clock: Double, index: Int, zone: String, truth: Truth, log: String) async throws {
        let minute = Double(index) + clock
        switch step {
        case .add, .takeOut, .rename:
            // The page offers only photos of the chapter.
            if step == .add, !isInChapter(device.library) { return }
            do {
                switch step {
                case .add: try await device.writer.add(photoIDs: ["p"], to: zone, at: t(minute))
                case .takeOut: try await device.writer.takeOut(photoIDs: ["p"], from: zone, at: t(minute))
                default: try await device.writer.rename(zone, to: "N\(index)")
                }
                if step != .rename { truth.isAdded = step == .add }
            } catch ChapterShareWriter.Failure.unknownZone {
                // This device never saw the zone, or knows that it is gone.
            }
        case .deleteChapter:
            // As the app does it: the photos stay without a chapter.
            device.library[trip] = nil
            put(device, R.photo("p", trip: nil, at: t(minute)))
            device.forgetsDeletions = false
            truth.wasDeleted = true
        case .mergeAway:
            device.library[trip] = nil
            put(device, R.photo("p", trip: "B", at: t(minute)))
            device.forgetsDeletions = true
            truth.wasMerged = true
        case .putChapterBack: put(device, R.trip("A", at: t(minute)))
        case .stop:
            try await device.writer.stop(zone)
            truth.isStopped = true
        case .suspend, .suspendAgain, .suspendOnceMore: break
        case .moveOut: put(device, R.photo("p", trip: "B", at: t(minute)))
        case .moveBack: put(device, R.photo("p", trip: "A", at: t(minute)))
        case .trash:
            var record = R.photo("p", trip: "A", at: t(minute))
            record.set("deletedAt", t(minute))
            put(device, record)
        case .purge: device.library[photo] = nil
        case .write: put(device, R.words("w", "v\(index)", photo: "p", at: t(minute)))
        case .seal:
            var record = R.words("w", "sealed\(index)", photo: "p", at: t(minute))
            record.set("sealedUntilBothWritten", true)
            put(device, record)
        case .deleteWords: device.library[words] = nil
        case .writeOnChapter: put(device, R.chapterWords("c", "c\(index)", key: "A", at: t(minute)))
        case .deleteOnChapter: device.library[chapterWords] = nil
        case .toggleSending: device.sendsOwnZone.toggle()
        case .toggleReading: device.readsOwnZone.toggle()
        case .toggleOnline: device.isOnline.toggle()
        case .loseAnswer, .stopMidway:
            if step == .loseAnswer { (device.fault, truth.lostAnAnswer) = (.lostAnswer, true) } else { device.savesLeft = 1 }
            _ = try? await pass(device, at: minute)
            device.fault = .none
            device.savesLeft = .max
            device.restart()
        case .pass, .passAgain, .passOnceMore:
            guard let report = try? await pass(device, at: minute + 0.5), report.failed.isEmpty, device.readsOwnZone else { return }
            if device.library[trip] == nil { XCTAssertTrue(device.server.names.isEmpty || report.missing == [zone], log) }
            // Right after its pass nothing is shown that this device's library forbids.
            let shown = device.server.shown(in: zone)
            guard device.library[trip] != nil else { return }
            if !isInChapter(device.library) { XCTAssertFalse(shown.contains(ChapterZone.recordName(.mediaItem, "p", in: zone)), log) }
            if device.library[words]?.fields["sealedUntilBothWritten"] != nil || device.library[words] == nil {
                XCTAssertFalse(shown.contains { $0.hasPrefix("v") }, log)
            }
        }
    }

    private func friend(_ step: FriendStep, server: ChapterServer, zone: String) {
        let photoName = ChapterZone.recordName(.mediaItem, "p", in: zone)
        let wordsName = ChapterZone.recordName(.memory, "w", in: zone)
        let isThere = server.records(zone)?.contains { $0.name == photoName } == true
        switch step {
        case .changePhoto: if isThere { server.friendWrites(photoName, .mediaItem, ["updatedAt": .date(t(99))], in: zone) }
        case .changeMark: if isThere { server.friendWrites(photoName, .mediaItem, ["deletedAt": .date(t(99))], in: zone) }
        case .deletePhoto: server.friendDeletes(photoName, in: zone)
        case .deletePicture: server.friendDeletes(ChapterZone.preview(ofPhoto: photoName), in: zone)
        case .changeWords:
            server.friendWrites(wordsName, .memory, ["text": .string("a friend's"), "updatedAt": .date(t(99))], in: zone)
        case .deleteWords: server.friendDeletes(wordsName, in: zone)
        case .changeTitle, .deleteTitle, .foreignTitle:
            let title = ChapterZone.recordName(.trip, "A", in: zone)
            if step != .changeTitle { server.friendDeletes(title, in: zone) }
            if step != .deleteTitle { server.friendWrites(title, step == .changeTitle ? .trip : nil, ["name": .string("a friend's name")], in: zone) }
        case .foreignType:
            server.friendDeletes(photoName, in: zone)
            server.friendWrites(photoName, nil, [:], in: zone)
        }
    }
}
