import Network
import XCTest

/// Settings → AI → Status says what to do for each kind of failure a custom
/// model's service answers with: a fake OpenAI-compatible service on this
/// Mac answers by model name the way OpenAI, DeepSeek and Anthropic
/// document their errors (status, headers and words). No real key is used,
/// keys stay in memory under UI testing, and nothing is sent anywhere else:
/// the one http:// address to a domain is stopped by macOS before it goes.
final class MomentsAIStatusUITests: XCTestCase {
    private let timeout: TimeInterval = 20
    private var app = XCUIApplication()
    private var service: FakeAIService?

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        let service = try FakeAIService()
        try service.start()
        self.service = service
    }

    override func tearDown() {
        service?.stop()
        app.terminate()
        super.tearDown()
    }

    func testStatusSaysWhatToDoForEachFailure() throws {
        let port = try XCTUnwrap(service?.port)
        openSettings()
        let address = try XCTUnwrap(find("settings.ai-address"), "Settings has no AI address field")
        replace(address, with: "http://127.0.0.1:\(port)/v1")
        let model = try XCTUnwrap(find("settings.ai-model"), "Settings has no model name field")
        let key = try XCTUnwrap(find("settings.ai-key"), "Settings has no API key field")
        reveal(key)
        key.click()
        key.typeText("test-key-0000")
        // All three filled in: Settings asks by itself.
        replace(model, with: "ok")
        expectStatus("Connected.", "ok")
        keepShot("connected")

        // Neighbours never say the same, so each line is the new answer's.
        let cases: [(model: String, says: String)] = [
            ("e401", "The API key is wrong or no longer valid. Copy it again from the service's website."),
            ("e402", "This account is out of credit. Moments carries on by itself after you top it up."),
            ("e429q", "This account's quota is used up. Moments carries on by itself after you top it up or use another key."),
            ("e429r", "Too many requests too quickly. Trying again in 20 seconds."),
            ("e403", "The service doesn't accept requests from this network (a regional limit). Turn on a proxy or use another service."),
            ("e404", "This service has no model called “e404”. Check the model name."),
            ("e500", "Something went wrong at the service's end. Moments tries again later."),
            ("e503", "The service is too busy right now. Moments tries again later."),
            ("e502html", "Something went wrong at the service's end. Moments tries again later."),
            ("badjson", "The model answered, but not in the form needed. Try another model."),
        ]
        // One field changed: asked when Test connection is clicked.
        for (name, says) in cases {
            replace(model, with: name)
            clickTestConnection()
            expectStatus(says, name)
            if name == "e401" { expectDetails(["HTTP 401", "Incorrect API key provided: sk-•••."], hiding: "revie") }
            keepShot(name)
        }

        // A service that takes the question and never answers is told within
        // half a minute, with how long it really waited.
        replace(model, with: "slow")
        clickTestConnection()
        expectStatus("No answer from the service after 30 seconds", "slow", timeout: 50)
        keepShot("slow")

        // Nothing listening at the address.
        replace(model, with: "ok")
        clickTestConnection()
        expectStatus("Connected.", "ok again")
        // Another port on the same host: the key stays, and a changed
        // address is tested when asked (12-05 review, item 25).
        replace(address, with: "http://127.0.0.1:1/v1")
        clickTestConnection()
        expectStatus("Can't reach this address. Check the address and the network.", "no service")
        keepShot("no-service")
        // macOS stops http:// to a domain: say that, not "check the network".
        // Another host gets an empty key box; with all three filled in
        // again, Settings asks by itself.
        replace(address, with: "http://example.com/v1")
        expectStatus("Fill in the address, model name and API key.", "another host's key box")
        reveal(key)
        key.click()
        key.typeText("test-key-2222")
        replace(model, with: "ok")
        expectStatus("Use an address that starts with https:// (macOS allows http:// only to this Mac).", "http to a domain")

        keepShot("http")
    }

    /// A key typed for one address never goes to another host, and the model
    /// is asked by itself only when the address, the model and the key were
    /// all filled in again; after a change to one or two of them, when Test
    /// connection is clicked (12-05 review, item 25).
    func testTheKeyStaysWithItsAddressAndOneChangeWaitsForTestConnection() throws {
        let service = try XCTUnwrap(self.service)
        let port = service.port
        openSettings()
        let address = try XCTUnwrap(find("settings.ai-address"), "Settings has no AI address field")
        replace(address, with: "http://127.0.0.1:\(port)/v1")
        let model = try XCTUnwrap(find("settings.ai-model"), "Settings has no model name field")
        let key = try XCTUnwrap(find("settings.ai-key"), "Settings has no API key field")
        reveal(key)
        key.click()
        key.typeText("test-key-1234")
        replace(model, with: "ok")
        expectStatus("Connected.", "all three filled in")
        let asked: Int = service.requestCount()

        // Asked once: one field changed afterwards waits for Test
        // connection, the model, and the address edited where it stands on
        // the same host.
        replace(model, with: "e401")
        settle(3)
        XCTAssertEqual(service.requestCount(), asked, "A changed model name was tested by itself after a test")
        replace(model, with: "ok")
        reveal(address)
        address.click()
        address.typeKey(.rightArrow, modifierFlags: .command)
        address.typeKey(.delete, modifierFlags: [])
        address.typeText("1")
        settle(3)
        XCTAssertEqual(service.requestCount(), asked, "An address edited in place was tested by itself")

        // Another host, the same service behind it: the key box empties and
        // nothing reaches the service, not even after Test connection.
        replace(address, with: "http://localhost:\(port)/v1")
        expectStatus("Fill in the address, model name and API key.", "another host")
        settle(3)
        XCTAssertEqual(service.requestCount(), asked, "Something was sent to the new address within 3 seconds")
        keepShot("key-cleared")
        clickTestConnection()
        settle(2)
        expectStatus("Fill in the address, model name and API key.", "Test connection without a key")
        XCTAssertEqual(service.requestCount(), asked, "Test connection sent the other address's key")

        // The address put back: its key comes back, and nothing is asked
        // until Test connection.
        replace(address, with: "http://127.0.0.1:\(port)/v1")
        settle(3)
        XCTAssertEqual(service.requestCount(), asked, "A changed address was tested by itself")
        clickTestConnection()
        expectStatus("Connected.", "the address put back, tested")
        XCTAssertEqual(service.requestCount(), asked + 1)

        // Only the model changed: the same.
        replace(model, with: "e401")
        settle(3)
        XCTAssertEqual(service.requestCount(), asked + 1, "A changed model name was tested by itself")
        clickTestConnection()
        expectStatus("The API key is wrong or no longer valid. Copy it again from the service's website.", "the model changed, tested")
        XCTAssertEqual(service.requestCount(), asked + 2)
    }

    func testProviderCustomSwitchSharedPrefixConfirmAndModelPicker() throws {
        let service = try XCTUnwrap(self.service)
        let port = service.port
        // The key goes on the pasteboard before Moments starts: on macOS a
        // `PasteButton` reads what the pasteboard can give when its window
        // comes forward, not when the pasteboard changes behind an app that
        // is already frontmost, so a key put there later leaves it disabled
        // and its click does nothing (seen in the Tart VM on 1.1.0 RC).
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("sk-sp-test123", forType: .string)
        openSettings()

        // 1. Switch Provider to a preset, then back to Custom -> must stay on Custom (not snap back).
        let provider = try XCTUnwrap(find("settings.ai-provider"), "Provider picker is missing")
        let address = try XCTUnwrap(find("settings.ai-address"), "Address field is missing")
        reveal(provider)
        provider.click()
        let openAIMenuItem = app.menuItems.matching(NSPredicate(format: "title CONTAINS %@", "OpenAI")).firstMatch
        XCTAssertTrue(openAIMenuItem.waitForExistence(timeout: 5), "OpenAI preset menu item missing")
        openAIMenuItem.click()
        XCTAssertEqual(address.value as? String, "https://api.openai.com/v1")

        provider.click()
        let customMenuItem = app.menuItems["Custom"].firstMatch
        XCTAssertTrue(customMenuItem.waitForExistence(timeout: 5), "Custom menu item missing")
        customMenuItem.click()
        settle(0.3)
        XCTAssertEqual(address.value as? String ?? "", "", "Switching back to Custom must clear preset address and not snap back")

        // 2. Pasting a shared-prefix key (`sk-sp-`) shows confirmation, does not set a guessed URL, and sends nothing.
        let pasteButton = try XCTUnwrap(find("settings.ai-paste-key"), "PasteButton is missing")
        reveal(pasteButton)
        let enabledDeadline = Date().addingTimeInterval(5)
        while !pasteButton.isEnabled && Date() < enabledDeadline { settle(0.1) }
        XCTAssertTrue(pasteButton.isEnabled, "Paste stays disabled with sk-sp-test123 on the pasteboard, so the click below would do nothing")
        pasteButton.click()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "settings.ai-shared-prefix-confirm").firstMatch.waitForExistence(timeout: 5),
            "Pasting sk-sp- without a preselected provider must show confirmation"
        )
        XCTAssertEqual(address.value as? String ?? "", "", "Unconfirmed sk-sp- must not populate a default third-party URL")
        settle(2)
        XCTAssertEqual(service.requestCount(), 0, "Unconfirmed shared-prefix paste must send no chat requests")
        XCTAssertEqual(service.modelListRequestCount(), 0, "Unconfirmed shared-prefix paste must send no model-list requests")

        // 3. Model list fetch switches to Picker, and Enter manually returns to TextField.
        replace(address, with: "http://127.0.0.1:\(port)/v1")
        let key = try XCTUnwrap(find("settings.ai-key"), "API key field is missing")
        reveal(key)
        key.click()
        key.typeText("test-key-0000")
        let fetchButton = try XCTUnwrap(find("settings.ai-fetch-models"), "Fetch models button is missing")
        reveal(fetchButton)
        fetchButton.click()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "settings.ai-model-picker").firstMatch.waitForExistence(timeout: 10),
            "Model Picker did not appear after fetching /v1/models"
        )
        XCTAssertGreaterThanOrEqual(service.modelListRequestCount(), 1)
        let manualButton = try XCTUnwrap(find("settings.ai-manual-model"), "Enter manually button is missing")
        reveal(manualButton)
        manualButton.click()
        XCTAssertNotNil(find("settings.ai-model", timeout: 5), "Manual entry TextField did not reappear")
    }

    func testPersonalCodingPlanShowsUpdatedManualTriggerTermsNotice() throws {
        openSettings()
        let provider = try XCTUnwrap(find("settings.ai-provider"), "Provider picker is missing")
        reveal(provider)
        provider.click()
        let codingMenuItem = app.menuItems.matching(NSPredicate(format: "title CONTAINS %@", "Coding Plan (China)")).firstMatch
        XCTAssertTrue(codingMenuItem.waitForExistence(timeout: 5), "Coding Plan (China) preset menu item missing")
        codingMenuItem.click()
        settle(0.4)
        XCTAssertFalse(
            settingsTexts(containing: "chapter judging, AI cover picking, and retries run only when you click a button", timeout: 5).isEmpty,
            "Personal coding plan must show the updated manual-trigger terms notice"
        )
        keepShot("personal-plan-notice")

        reveal(provider)
        provider.click()
        let openAIMenuItem = app.menuItems.matching(NSPredicate(format: "title CONTAINS %@", "OpenAI")).firstMatch
        XCTAssertTrue(openAIMenuItem.waitForExistence(timeout: 5), "OpenAI preset menu item missing")
        openAIMenuItem.click()
        settle(0.4)
        XCTAssertTrue(
            settingsTexts(containing: "chapter judging, AI cover picking, and retries run only when you click a button", timeout: 1).isEmpty,
            "Pay-as-you-go preset must not show the personal coding-plan terms notice"
        )
    }

    private func clickTestConnection(file: StaticString = #filePath, line: UInt = #line) {
        guard let test = find("settings.ai-test") else {
            XCTFail("Settings has no Test connection", file: file, line: line)
            return
        }
        reveal(test)
        test.click()
    }

    /// The Settings window as it reads now, kept with the results (and, on a
    /// GitHub Mac, printed in the log): each failure's line, for comparing
    /// with the approved after-image row by row.
    private func keepShot(_ name: String) {
        showAISection()
        let window = app.windows.containing(.any, identifier: "settings.page").firstMatch
        let attachment = XCTAttachment(screenshot: window.exists ? window.screenshot() : app.screenshot())
        attachment.name = "ai-status-\(name)-evidence"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: Reading the status

    private func expectStatus(_ expected: String, _ name: String, timeout wait: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(wait)
        var seen: [String] = []
        while Date() < deadline {
            seen = texts(of: "settings.ai-status")
            if seen.contains(where: { (text: String) -> Bool in text.contains(expected) }) { return }
            // The words themselves, in case this macOS hangs the identifier
            // on an element that doesn't carry them.
            if showsText(expected) { return }
            settle(0.5)
        }
        XCTFail("\(name): the status never said “\(expected)”; it says \(seen)", file: file, line: line)
    }

    /// Opens "Details" and checks the service's own words, without the key.
    private func expectDetails(_ parts: [String], hiding secret: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let first = parts.first else { return }
        showAISection()
        guard let toggle = find("settings.ai-details-toggle") else {
            XCTFail("No Details under the status", file: file, line: line)
            return
        }
        // The words are looked for in every kind of element, in case the
        // identifier doesn't reach the text that shows them. A second click
        // only when the first showed nothing (a click that just made the
        // window key); what the section held goes to the log each time.
        var words: [String] = []
        for attempt in 1...2 {
            reveal(toggle)
            toggle.click()
            words = settingsTexts(containing: first, timeout: 3)
            if !words.isEmpty { break }
            print("AI-SECTION-BEGIN after click \(attempt)\n\(aiSectionTree())\nAI-SECTION-END")
        }
        guard !words.isEmpty else {
            XCTFail("Details did not open", file: file, line: line)
            return
        }
        let joined: String = words.joined(separator: " | ")
        for part in parts {
            XCTAssertTrue(joined.contains(part), "Details lack “\(part)”: \(joined)", file: file, line: line)
        }
        XCTAssertFalse(joined.contains(secret), "Details show part of the key: \(joined)", file: file, line: line)
    }

    /// Every text in the Settings window that contains `text`, whatever kind
    /// of element carries it, read from one snapshot of the window at a time.
    private func settingsTexts(containing text: String, timeout wait: TimeInterval) -> [String] {
        let deadline = Date().addingTimeInterval(wait)
        repeat {
            let found: [String] = settingsSnapshots()
                .flatMap { (node: XCUIElementSnapshot) -> [String] in [node.label, node.title, node.value as? String ?? ""] }
                .filter { (words: String) -> Bool in words.contains(text) }
            if !found.isEmpty { return found }
            settle(0.5)
        } while Date() < deadline
        return []
    }

    private func settingsSnapshots() -> [XCUIElementSnapshot] {
        let window: XCUIElement = app.windows.containing(.any, identifier: "settings.page").firstMatch
        guard let root = try? window.snapshot() else { return [] }
        var nodes: [XCUIElementSnapshot] = []
        var stack: [XCUIElementSnapshot] = [root]
        while let node = stack.popLast() {
            nodes.append(node)
            stack.append(contentsOf: node.children)
        }
        return nodes
    }

    /// The AI section's elements, one per line, for the log when Details
    /// can't be read: what kind each is, where, and what it says.
    private func aiSectionTree() -> String {
        let nodes: [XCUIElementSnapshot] = settingsSnapshots()
        let top: CGFloat = nodes.first(where: { (node: XCUIElementSnapshot) -> Bool in node.identifier == "settings.ai-enabled" })?.frame.minY ?? 0
        let lines: [String] = nodes
            .filter { (node: XCUIElementSnapshot) -> Bool in node.frame.minY >= top - 4 }
            .sorted { (a: XCUIElementSnapshot, b: XCUIElementSnapshot) -> Bool in a.frame.minY < b.frame.minY }
            .prefix(150)
            .map { (node: XCUIElementSnapshot) -> String in
                let value: String = node.value.map { (value: Any) -> String in String(describing: value) } ?? ""
                return "type=\(node.elementType.rawValue) id=\(node.identifier) label=\(node.label) value=\(value.prefix(120)) frame=\(node.frame)"
            }
        return lines.joined(separator: "\n")
    }

    private func showsText(_ text: String) -> Bool {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).firstMatch.exists
    }

    private func texts(of identifier: String) -> [String] {
        let element: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        guard element.exists else { return [] }
        let parts: [XCUIElement] = [element] + element.descendants(matching: .any).allElementsBoundByIndex
        return parts.flatMap { (part: XCUIElement) -> [String] in [part.label, part.title, part.value as? String ?? ""] }
            .filter { (text: String) -> Bool in !text.isEmpty }
    }

    // MARK: Moving around

    private func openSettings() {
        app = XCUIApplication()
        app.launchArguments = ["-MomentsUITesting", "-AppleLanguages", "(en)", "-AppleLocale", "en", "-moments.ai.engine", "cloud"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: timeout), "Moments is not the frontmost app")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: timeout), "Moments opened no window")
        app.openSettings()
        XCTAssertNotNil(find("settings.page"), "Settings did not open")
        // The AI rows are on the AI & Films tab.
        app.showSettingsTab(.aiFilms)
    }

    private func find(_ identifier: String, timeout wait: TimeInterval? = nil) -> XCUIElement? {
        let element: XCUIElement = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        return element.waitForExistence(timeout: wait ?? timeout) ? element : nil
    }

    /// Scrolls until the AI section starts near the top of the page, so its
    /// status and Details are on the screen as well: a GitHub Mac's screen is
    /// shorter than the Settings window, and its Dock covers the bottom.
    private func showAISection() {
        guard let page = find("settings.page", timeout: 5), let toggle = find("settings.ai-enabled", timeout: 5) else { return }
        for _ in 0..<14 {
            app.assertForeground()
            let offset: CGFloat = toggle.frame.minY - page.frame.minY
            if offset >= 0 && offset <= 160 { return }
            page.scroll(byDeltaX: 0, deltaY: offset < 0 ? 120 : -120)
            settle(0.3)
        }
    }

    /// Scrolls the Settings page, up or down, until the control can be clicked.
    private func reveal(_ element: XCUIElement) {
        guard let page = find("settings.page", timeout: 5) else { return }
        for _ in 0..<14 {
            app.assertForeground()
            if element.exists && element.isHittable { return }
            let above: Bool = element.exists && element.frame.midY < page.frame.midY
            page.scroll(byDeltaX: 0, deltaY: above ? 250 : -250)
            settle(0.4)
        }
    }

    private func replace(_ field: XCUIElement, with text: String) {
        reveal(field)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}

/// An OpenAI-compatible chat service on this Mac's loopback address only.
/// The model name picks the answer: "ok" organizes the note (and says what
/// kind a chapter was, when asked that), "slow" takes the question and
/// never answers, "paced" answers a chapter's question after two seconds
/// and turns down any that would make more than twelve at once (a 429 that
/// names no wait), the others answer with one error as the services' own
/// documentation shows it.
final class FakeAIService: @unchecked Sendable {
    enum Failure: Error { case notListening }

    private struct Reply {
        var status: Int
        var reason: String
        var type = "application/json"
        var headers: [String: String] = [:]
        var body: Data
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "moments.fake-ai")
    /// Questions "slow" took and never answers, kept open until the end.
    private var held: [NWConnection] = []
    /// Questions about a chapter's kind, by the model they named.
    private var chapterQuestions: [String: Int] = [:]
    /// Questions about a chapter's kind answered with a kind.
    private var chapterAnswers = 0
    /// What "paced" saw: questions, at once now and at most, turned down,
    /// and answers by the question's words (one chapter, one question).
    private var paced = Paced()
    /// Every chat request that reached the service (excludes `GET /v1/models`).
    private var requests = 0
    /// Every `GET .../models` request that reached the service.
    private var modelListRequests = 0
    private(set) var port: UInt16 = 0

    struct Paced {
        var asked = 0
        var out = 0
        var mostOut = 0
        var refused = 0
        var answered: [String: Int] = [:]
    }

    /// "paced": the most questions at once it takes, and how long each takes.
    static let pacedLimit = 12
    static let pacedDelay: TimeInterval = 2

    /// What "paced" saw so far.
    func pacedTally() -> Paced {
        queue.sync { paced }
    }

    /// The key the model "wrongkey" turns down, as a service does a key it
    /// took back: the made-up key the tests launch with. Any other key it takes.
    static let refusedKey = "test-key-0000"

    /// How many questions about a chapter's kind named `model` so far.
    func chapterQuestionCount(model: String) -> Int {
        queue.sync { chapterQuestions[model] ?? 0 }
    }

    /// How many questions about a chapter's kind were answered with a kind.
    func chapterAnswerCount() -> Int {
        queue.sync { chapterAnswers }
    }

    /// How many chat requests reached the service (excludes `GET /v1/models`).
    func requestCount() -> Int {
        queue.sync { requests }
    }

    /// How many `GET .../models` requests reached the service.
    func modelListRequestCount() -> Int {
        queue.sync { modelListRequests }
    }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { (state: NWListener.State) in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] (connection: NWConnection) in self?.accept(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 10)
        guard let port = listener.port?.rawValue, port != 0 else { throw Failure.notListening }
        self.port = port
    }

    func stop() {
        queue.sync {
            for connection in held { connection.cancel() }
            held = []
        }
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] (data: Data?, _: NWConnection.ContentContext?, isComplete: Bool, error: NWError?) in
            guard let self else { return }
            var buffer: Data = buffer
            if let data { buffer.append(data) }
            if let request = Self.request(in: buffer) {
                if request.method == "GET", request.path.hasSuffix("/models") {
                    self.answerModels(on: connection)
                } else {
                    self.answer(request.question, key: request.key, on: connection)
                }
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.read(connection, buffer)
            }
        }
    }

    /// The HTTP method, path, JSON body and key (`Authorization: Bearer`) once complete.
    private static func request(in buffer: Data) -> (method: String, path: String, question: [String: Any], key: String)? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let requestLineParts = (lines.first ?? "").split(separator: " ")
        let method = requestLineParts.first.map(String.init)?.uppercased() ?? "POST"
        let rawPath = requestLineParts.dropFirst().first.map(String.init) ?? ""
        let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath
        var length = 0
        var key = ""
        for line in lines.dropFirst() {
            let parts: [String] = line.components(separatedBy: ":")
            guard parts.count >= 2 else { continue }
            let value: String = parts.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
            switch parts[0].lowercased() {
            case "content-length": length = Int(value) ?? 0
            case "authorization": key = value.hasPrefix("Bearer ") ? String(value.dropFirst(7)) : value
            default: break
            }
        }
        let body = Data(buffer[end.upperBound...])
        guard body.count >= length else { return nil }
        let question: [String: Any] = ((try? JSONSerialization.jsonObject(with: body.prefix(length))) as? [String: Any]) ?? [:]
        return (method, path, question, key)
    }

    private func answerModels(on connection: NWConnection) {
        modelListRequests += 1
        let payload: [String: Any] = [
            "object": "list",
            "data": [
                ["id": "ok"],
                ["id": "model-b"],
            ],
        ]
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        send(Reply(status: 200, reason: "OK", body: body), on: connection)
    }

    private func answer(_ question: [String: Any], key: String, on connection: NWConnection) {
        requests += 1
        let model: String = question["model"] as? String ?? ""
        let messages: [[String: Any]] = question["messages"] as? [[String: Any]] ?? []
        // The chapter judge's question starts its facts with this line.
        let aboutAChapter = messages.contains { (message: [String: Any]) -> Bool in
            (message["content"] as? String)?.contains("Stretch to judge:") ?? false
        }
        if aboutAChapter { chapterQuestions[model, default: 0] += 1 }
        if model == "paced", aboutAChapter {
            let words: String = messages.compactMap { (message: [String: Any]) -> String? in message["content"] as? String }.joined(separator: "\n")
            pace(words, on: connection)
            return
        }
        guard let reply = Self.reply(for: model, key: key, aboutAChapter: aboutAChapter) else {
            held.append(connection)
            return
        }
        if aboutAChapter, reply.status == 200 { chapterAnswers += 1 }
        send(reply, on: connection)
    }

    /// "paced", on the service's queue: two seconds for each question, more
    /// than twelve at once turned down at once.
    private func pace(_ words: String, on connection: NWConnection) {
        paced.asked += 1
        guard paced.out < Self.pacedLimit else {
            paced.refused += 1
            let error: [String: Any] = ["message": "Rate limit reached for requests", "type": "requests", "param": NSNull(), "code": "rate_limit_exceeded"]
            let body: Data = (try? JSONSerialization.data(withJSONObject: ["error": error])) ?? Data()
            send(Reply(status: 429, reason: "Too Many Requests", body: body), on: connection)
            return
        }
        paced.out += 1
        paced.mostOut = max(paced.mostOut, paced.out)
        queue.asyncAfter(deadline: .now() + Self.pacedDelay) { [weak self] in
            guard let self else { return }
            self.paced.out -= 1
            self.paced.answered[words, default: 0] += 1
            self.chapterAnswers += 1
            let message: [String: Any] = ["role": "assistant", "content": #"{"kind":"trip","confidence":"high","reason":"Synthetic: a few days away for their own sake."}"#]
            let choice: [String: Any] = ["index": 0, "message": message, "finish_reason": "stop"]
            let body: Data = (try? JSONSerialization.data(withJSONObject: ["id": "chatcmpl-fake", "object": "chat.completion", "model": "paced", "choices": [choice]])) ?? Data()
            self.send(Reply(status: 200, reason: "OK", body: body), on: connection)
        }
    }

    private func send(_ reply: Reply, on connection: NWConnection) {
        var head = "HTTP/1.1 \(reply.status) \(reply.reason)\r\nContent-Type: \(reply.type)\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n"
        for (name, value) in reply.headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        connection.send(content: Data(head.utf8) + reply.body, completion: .contentProcessed { (_: NWError?) in connection.cancel() })
    }

    private static func reply(for model: String, key: String, aboutAChapter: Bool) -> Reply? {
        func json(_ object: [String: Any]) -> Data {
            (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        }
        func error(_ status: Int, _ reason: String, _ message: String, type: String, code: String?, headers: [String: String] = [:]) -> Reply {
            let error: [String: Any] = ["message": message, "type": type, "param": NSNull(), "code": code ?? NSNull()]
            return Reply(status: status, reason: reason, headers: headers, body: json(["error": error]))
        }
        func chat(_ content: String) -> Reply {
            let message: [String: Any] = ["role": "assistant", "content": content]
            let choice: [String: Any] = ["index": 0, "message": message, "finish_reason": "stop"]
            return Reply(status: 200, reason: "OK", body: json(["id": "chatcmpl-fake", "object": "chat.completion", "model": model, "choices": [choice]]))
        }
        func badKey() -> Reply {
            error(401, "Unauthorized", "Incorrect API key provided: sk-revie************0000. You can find your API key at https://platform.openai.com/account/api-keys.", type: "invalid_request_error", code: "invalid_api_key")
        }
        switch model {
        case "slow":
            return nil
        case "e401":
            return badKey()
        case "wrongkey" where key == refusedKey:
            // Until another key is typed in Settings; then as "ok".
            return badKey()
        case "e402":
            // DeepSeek's words for a spent balance.
            return error(402, "Payment Required", "Insufficient Balance", type: "unknown_error", code: "invalid_request_error")
        case "e403":
            return error(403, "Forbidden", "Country, region, or territory not supported", type: "request_forbidden", code: "unsupported_country_region_territory")
        case "e404":
            return error(404, "Not Found", "The model `e404` does not exist or you do not have access to it.", type: "invalid_request_error", code: "model_not_found")
        case "e429q":
            return error(429, "Too Many Requests", "You exceeded your current quota, please check your plan and billing details. For more information on this error, read the docs: https://platform.openai.com/docs/guides/error-codes/api-errors.", type: "insufficient_quota", code: "insufficient_quota")
        case "e429r":
            return error(429, "Too Many Requests", "Rate limit reached for e429r in organization org-fake on requests per min (RPM): Limit 3, Used 3, Requested 1. Please try again in 20s.", type: "requests", code: "rate_limit_exceeded", headers: ["Retry-After": "20"])
        case "e500":
            return error(500, "Internal Server Error", "The server had an error while processing your request. Sorry about that!", type: "server_error", code: nil)
        case "e502html":
            let page = "<html><head><title>502 Bad Gateway</title></head><body><center><h1>502 Bad Gateway</h1></center><hr><center>nginx</center></body></html>"
            return Reply(status: 502, reason: "Bad Gateway", type: "text/html", body: Data(page.utf8))
        case "e503":
            return error(503, "Service Unavailable", "The server is overloaded or not ready yet.", type: "server_error", code: nil, headers: ["Retry-After": "5"])
        case "badjson":
            return chat("Sure! Your note is about a quiet afternoon by the river.")
        default:
            if aboutAChapter {
                return chat(#"{"kind":"trip","confidence":"high","reason":"Synthetic: a few days away for their own sake."}"#)
            }
            return chat(#"{"placeName":"","placeDescription":"","memory":"A quiet afternoon.","memoryScope":"photo"}"#)
        }
    }
}
