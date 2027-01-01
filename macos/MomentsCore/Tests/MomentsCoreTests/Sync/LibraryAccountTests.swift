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
            #expect(try ask("b", root, empty: true) == .adopt)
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
            #expect(try ask("a", root) == .adopt)
            #expect(try ask("b", root) == .anothersLibrary)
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
