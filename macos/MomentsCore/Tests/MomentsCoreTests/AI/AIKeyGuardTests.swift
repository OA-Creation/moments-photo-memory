import MomentsCore
import XCTest

/// A key typed for one service never goes to another (12-05 review, item 25).
final class AIKeyGuardTests: XCTestCase {
    func testTheHostSaysWhoseServiceItIs() {
        XCTAssertEqual(AIKeyGuard.host(of: "https://API.DeepSeek.com/v1"), "api.deepseek.com")
        XCTAssertEqual(AIKeyGuard.host(of: "  https://api.example.com:8443/v1/  "), "api.example.com")
        XCTAssertEqual(AIKeyGuard.host(of: "http://127.0.0.1:8080/v1"), "127.0.0.1")
        XCTAssertEqual(AIKeyGuard.host(of: "http://localhost:1/v1"), "localhost")
        XCTAssertNil(AIKeyGuard.host(of: ""))
        XCTAssertNil(AIKeyGuard.host(of: "https://"))
        XCTAssertNil(AIKeyGuard.host(of: "h"))
        XCTAssertNil(AIKeyGuard.host(of: "api.example.com/v1"), "Without https:// it names no host yet")
        XCTAssertEqual(AIKeyGuard.tie(for: "https://API.DeepSeek.com/v1"), "api.deepseek.com")
        XCTAssertEqual(AIKeyGuard.tie(for: "https://api.deeps"), "api.deeps")
        XCTAssertEqual(AIKeyGuard.tie(for: ""), "")
        XCTAssertEqual(AIKeyGuard.tie(for: "https:/"), "")
    }

    func testAnotherHostIsAnotherService() {
        let address = "https://api.deepseek.com/v1"
        // The same service.
        XCTAssertFalse(AIKeyGuard.changesHost(from: address, to: "https://api.deepseek.com/v2"))
        XCTAssertFalse(AIKeyGuard.changesHost(from: address, to: "https://api.deepseek.com:443/v1"))
        XCTAssertFalse(AIKeyGuard.changesHost(from: address, to: "https://API.deepseek.com/v1"))
        XCTAssertFalse(AIKeyGuard.changesHost(from: address, to: " https://api.deepseek.com/v1 "))
        XCTAssertFalse(AIKeyGuard.changesHost(from: "", to: "h"))
        // Another host, a letter off, a longer name, or none while typing.
        XCTAssertTrue(AIKeyGuard.changesHost(from: address, to: "https://api.deepseek.co/v1"))
        XCTAssertTrue(AIKeyGuard.changesHost(from: address, to: "https://api.deepseek.com.example.org/v1"))
        XCTAssertTrue(AIKeyGuard.changesHost(from: address, to: "https://api.openai.com/v1"))
        XCTAssertTrue(AIKeyGuard.changesHost(from: address, to: "h"))
        XCTAssertTrue(AIKeyGuard.changesHost(from: address, to: ""))
        XCTAssertTrue(AIKeyGuard.changesHost(from: "", to: address))
        XCTAssertTrue(AIKeyGuard.changesHost(from: "http://127.0.0.1:5000/v1", to: "http://localhost:5000/v1"))
    }

    func testAKeyGoesOnlyToTheHostItWasTypedFor() {
        XCTAssertTrue(AIKeyGuard.fits(keyHost: "api.deepseek.com", address: "https://api.deepseek.com/v1"))
        XCTAssertTrue(AIKeyGuard.fits(keyHost: "api.deepseek.com", address: "https://API.deepseek.com:443/beta"))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: "api.deepseek.com", address: "https://api.deepseek.co/v1"))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: "api.deepseek.com", address: "https://api.deep"))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: "api.deepseek.com", address: "https://evil.example/api.deepseek.com"))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: "api.deepseek.com", address: ""))
        // Typed before any address: it goes to no host, and an address
        // without one gets no key either.
        XCTAssertFalse(AIKeyGuard.fits(keyHost: "", address: "https://api.deepseek.com/v1"))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: "", address: "http://127.0.0.1:5000/v1"))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: "", address: ""))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: "", address: "api.deepseek.com/v1"))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: "", address: "https:/"))
        // Not tied yet: as before (the app ties it at launch), to a host only.
        XCTAssertTrue(AIKeyGuard.fits(keyHost: nil, address: "https://api.deepseek.com/v1"))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: nil, address: "api.deepseek.com/v1"))
        XCTAssertFalse(AIKeyGuard.fits(keyHost: nil, address: ""))
    }

    func testAKeyCaughtGoingIntoTheKeychainGoesNowhere() {
        let caught = AIKeyGuard.keyBeingKept
        for address in ["https://api.deepseek.com/v1", "http://127.0.0.1:5000/v1", "http://localhost/v1", "", "h", caught, "https://\(caught)/v1"] {
            XCTAssertFalse(AIKeyGuard.fits(keyHost: caught, address: address), address)
            XCTAssertEqual(AIKeyGuard.keyShown(kept: "test-key-1234", keyHost: caught, address: address), "", address)
            XCTAssertNotEqual(AIKeyGuard.tie(for: address), caught, address)
        }
    }

    func testTheKeyBoxShowsTheKeyOnlyForItsOwnHost() {
        let key = "test-key-1234"
        let host = "api.deepseek.com"
        XCTAssertEqual(AIKeyGuard.keyShown(kept: key, keyHost: host, address: "https://api.deepseek.com/v1"), key)
        XCTAssertEqual(AIKeyGuard.keyShown(kept: key, keyHost: host, address: "https://api.deepseek.com/beta"), key)
        XCTAssertEqual(AIKeyGuard.keyShown(kept: key, keyHost: host, address: "https://api.deepseek.co/v1"), "")
        XCTAssertEqual(AIKeyGuard.keyShown(kept: key, keyHost: host, address: "https://api.dee"), "")
        XCTAssertEqual(AIKeyGuard.keyShown(kept: key, keyHost: host, address: ""), "")
        XCTAssertEqual(AIKeyGuard.keyShown(kept: nil, keyHost: host, address: "https://api.deepseek.com/v1"), "")
        // A key typed before any address shows only while there is none.
        XCTAssertEqual(AIKeyGuard.keyShown(kept: key, keyHost: "", address: ""), key)
        XCTAssertEqual(AIKeyGuard.keyShown(kept: key, keyHost: "", address: "https://api.deepseek.com/v1"), "")
    }

    func testSettingsAsksTheModelOnlyWhenTheSetupIsWholeAgainOrAskedFor() {
        let all: Set<AIKeyGuard.Field> = [.address, .model, .key]
        XCTAssertTrue(AIKeyGuard.testsConnection(asked: true, switched: false, edited: []))
        XCTAssertTrue(AIKeyGuard.testsConnection(asked: false, switched: true, edited: []))
        XCTAssertTrue(AIKeyGuard.testsConnection(asked: false, switched: false, edited: all))
        XCTAssertFalse(AIKeyGuard.testsConnection(asked: false, switched: false, edited: []))
        XCTAssertFalse(AIKeyGuard.testsConnection(asked: false, switched: false, edited: [.address]))
        XCTAssertFalse(AIKeyGuard.testsConnection(asked: false, switched: false, edited: [.model]))
        XCTAssertFalse(AIKeyGuard.testsConnection(asked: false, switched: false, edited: [.key]))
        XCTAssertFalse(AIKeyGuard.testsConnection(asked: false, switched: false, edited: [.address, .key]))
        XCTAssertFalse(AIKeyGuard.testsConnection(asked: false, switched: false, edited: [.model, .key]))
    }

    func testSettingsAsksByItselfOnlyWhenAllThreeAreNewSinceItLastAsked() {
        var edits = AIKeyGuard.Edits()
        edits.changed(.address)
        edits.changed(.model)
        XCTAssertFalse(edits.asksByItself, "Two of three")
        edits.changed(.key)
        XCTAssertTrue(edits.asksByItself, "All three filled in again")
        edits.asked()
        XCTAssertFalse(edits.asksByItself)
        // After a test, one or two fields changed wait for Test connection,
        // the address edited on the same host too.
        edits.changed(.model)
        XCTAssertFalse(edits.asksByItself, "A changed model after a test")
        edits.changed(.address)
        XCTAssertFalse(edits.asksByItself, "A changed address after a test")
        edits.changed(.key)
        XCTAssertTrue(edits.asksByItself, "All three again since the test")
    }

    func testAnotherHostTakesTheKeyOutOfWhatWasFilledIn() {
        var edits = AIKeyGuard.Edits()
        edits.changed(.key)
        edits.changed(.model)
        // The key box empties for the other host: its key was not typed for it.
        edits.changed(.address, toAnotherHost: true)
        XCTAssertFalse(edits.asksByItself)
        XCTAssertEqual(edits.fields, [.model, .address])
        edits.changed(.key)
        XCTAssertTrue(edits.asksByItself, "The key typed again for the new host")
        // The same host edited where it stands keeps the key counted.
        var sameHost = AIKeyGuard.Edits()
        sameHost.changed(.key)
        sameHost.changed(.model)
        sameHost.changed(.address)
        XCTAssertTrue(sameHost.asksByItself)
    }

    func testASwitchIsTestedOnceAsItWasAndAnEditSettlesIt() {
        var edits = AIKeyGuard.Edits()
        edits.switched()
        XCTAssertTrue(edits.asksByItself, "AI turned on: the setup as it was")
        edits.asked()
        XCTAssertFalse(edits.asksByItself, "Tested once")
        // An edit after the switch: the fields say when.
        edits.switched()
        edits.changed(.model)
        XCTAssertFalse(edits.asksByItself, "A switch then one field changed")
        // A switch to a setup not filled in tests nothing later.
        var incomplete = AIKeyGuard.Edits()
        incomplete.switched()
        incomplete.settleSwitch()
        incomplete.changed(.key)
        XCTAssertFalse(incomplete.asksByItself, "The key filled in after a switch to an incomplete setup")
    }

    func testOpeningSettingsStartsAfresh() {
        var edits = AIKeyGuard.Edits()
        edits.changed(.address)
        edits.changed(.model)
        edits.switched()
        edits.appeared()
        XCTAssertEqual(edits, AIKeyGuard.Edits())
        edits.changed(.key)
        XCTAssertFalse(edits.asksByItself, "What was changed before Settings opened again doesn't count")
    }
}
