import Foundation
@testable import MomentsCore
import Testing

@Suite("Whose library a Mac has")
struct LibraryAccountTests {
    private func inRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryAccountTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func ask(_ account: String, _ root: URL, empty: Bool = false) throws -> LibraryAccount.Answer {
        try LibraryAccount.ask(accountID: account, root: root, libraryIsEmpty: { empty })
    }

    private func store(_ account: String, _ root: URL) throws -> SyncStateStore {
        try SyncStateStore(folder: SyncStateStore.accountFolder(root: root, accountID: account))
    }

    @Test("Once written down, only that account syncs")
    func marked() throws {
        try inRoot { root in
            #expect(try ask("a", root) == .adopt, "a new library")
            try LibraryAccount.set(accountID: "a", root: root)
            #expect(try ask("a", root) == .maySync)
            #expect(try ask("b", root) == .anothersLibrary)
            #expect(try ask("b", root, empty: true) == .takeOver)
            // A folder of its own says nothing any more.
            _ = try store("b", root)
            #expect(try ask("b", root) == .anothersLibrary)
            try LibraryAccount.set(accountID: "b", root: root)
            #expect(try ask("b", root) == .maySync)
            #expect(try ask("a", root) == .anothersLibrary)
        }
    }

    @Test("A library from before belongs to the account it was last used with")
    func older() throws {
        try inRoot { root in
            _ = try store("a", root)
            #expect(try ask("a", root) == .adopt)
            #expect(try ask("b", root) == .anothersLibrary, "signed out, then somebody else")
            _ = try store("b", root)
            try OwnLibrary.setPerson(accountID: "a", root: root)
            // Signed out: the person is forgotten, not whose library it is.
            try LibraryAccount.keepLast(root: root)
            try OwnLibrary.forgetPerson(root: root)
            #expect(try ask("b", root) == .anothersLibrary)
            #expect(try ask("a", root) == .maySync)
        }
    }

    @Test("Signed out before the update: the account that synced last")
    func lastOfSeveral() throws {
        try inRoot { root in
            for (account, time) in [("a", 2_000.0), ("b", 1_000.0)] {
                let folder = try store(account, root).folder
                let file: URL = folder.appendingPathComponent("settings.json")
                try Data("{}".utf8).write(to: file)
                for url in [file, folder.appendingPathComponent("bases")] where FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path)
                }
            }
            #expect(try ask("b", root) == .anothersLibrary)
            #expect(try ask("c", root) == .anothersLibrary)
            #expect(try ask("a", root) == .adopt)
        }
    }

    @Test("A move forgets what the account last synced here, and keeps its settings")
    func moveForgets() throws {
        try inRoot { root in
            try LibraryAccount.set(accountID: "a", root: root)
            let account = try store("b", root)
            try account.saveSettings(.init(scope: .selectedTrips(["trip"])))
            let own: URL = SyncStateStore.engineFolder(accountFolder: account.folder, space: .own)
            let engine = try SyncStateStore(folder: own)
            try engine.saveEngineState(Data("x".utf8), for: .privateDatabase)
            try OwnLibrary.noteRead(in: own)
            try LibraryAccount.move(to: "b", root: root)
            #expect(try ask("b", root) == .maySync)
            #expect(try store("b", root).loadSettings().scope == .selectedTrips(["trip"]))
            let opened = try SyncStateStore(folder: own)
            #expect(opened.engineState(for: .privateDatabase) == nil)
            #expect(!opened.isCatchingUpAfterRestore)
            #expect(!FileManager.default.fileExists(atPath: own.appendingPathComponent(OwnLibrary.readFileName).path))
        }
    }

    /// Nothing would tell a fresh engine that the share is gone.
    @Test("After a move, the account's share is read from iCloud again")
    func moveForgetsTheShare() throws {
        for (role, received) in [(SyncStateStore.Role.owner, false), (.participant, true)] {
            try inRoot { root in
                try store("b", root).saveSettings(.init(partnerAccountID: "p", role: role, zoneOwnerName: "p"))
                for _ in 0..<2 {
                    try LibraryAccount.move(to: "b", root: root)
                    #expect(try store("b", root).loadSettings() == .init(receivedStays: received ? true : nil))
                    #expect(try store("b", root).formerPartner(among: []) == ShareHistory.unknownPartner)
                }
            }
        }
    }

    @Test("What can't be read is not missing")
    func damaged() throws {
        try inRoot { root in
            try FileManager.default.createDirectory(at: root.appendingPathComponent("library-account"), withIntermediateDirectories: true)
            #expect(throws: (any Error).self) { try ask("a", root) }
        }
    }

    @Test("A move is offered only into an iCloud without a library, and out of no share")
    func move() throws {
        try inRoot { root in
            let before = try store("a", root)
            func mayMove(_ zones: [String] = ["_defaultZone"]) -> Bool { LibraryAccount.mayMove(to: "b", root: root, zones: zones) }
            #expect(mayMove())
            #expect(mayMove([]))
            #expect(!mayMove(["_defaultZone", SyncStateStore.ownZoneName]))
            #expect(!mayMove([SyncStateStore.defaultZoneName]))
            for settings: SyncStateStore.Settings in [
                .init(role: .owner), .init(partnerAccountID: "p", role: .participant), .init(receivedStays: true)
            ] {
                try before.saveSettings(settings)
                #expect(!mayMove())
            }
            try before.saveSettings(.init())
            #expect(mayMove())
            let file: URL = before.folder.appendingPathComponent("settings.json")
            try Data("x".utf8).write(to: file)
            #expect(!mayMove(), "settings that can't be read")
        }
    }
}
