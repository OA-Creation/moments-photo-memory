import XCTest

/// The iPhone release tour: every page, sheet, notice and empty state once,
/// on synthetic data, in Chinese and English, light and dark, so the owner
/// can look over the whole iPhone app on four overview images before a
/// release (`scripts/preflight.py`).
///
/// One file per page (`<Page>TourUITests.swift`, named after the page's
/// folder in macos/Sources/MomentsPhone), each a subclass of this one with
/// its own group number (`begin("NN", "中文名")`; `scripts/check_tour.py`
/// keeps every number used once), so page threads never edit each other's
/// files. A stop: open the state, `shot("NN", "中文名")`; a stop that cannot
/// be reached: `missing("NN", "中文名", "why")`. Each group ends with
/// `finish()`, which fails it when a stop was missed, after every other
/// shot was taken.
///
/// It runs only when the tour is asked for (ios.yml, suite "tour", always
/// on a GitHub Mac: its shots go into the public log), once per language
/// and appearance: `MOMENTS_TOUR_LANGUAGE` and `MOMENTS_TOUR_APPEARANCE`
/// (set by the workflow with the `TEST_RUNNER_` prefix). Without them every
/// group is skipped, so the pull-request run of the iPhone UI tests never
/// tours. Each shot is named `tour.<variant>.<group>-<shot>`, the variant
/// being `iphone-<language>-<appearance>`; each group leaves a JSON list of
/// its shots, which `scripts/contact_sheet.py` lays out.
class PhoneTourCase: PhoneUITestCase {
    private var group = ""
    private var groupTitle = ""
    private var shots: [[String: String]] = []
    private var stopped: [String] = []
    private var finishing = false

    var language: String { Self.environment("MOMENTS_TOUR_LANGUAGE") ?? "en" }
    var appearance: String { Self.environment("MOMENTS_TOUR_APPEARANCE") ?? "light" }
    /// How the shots of this run are filed: `iphone-zh-Hans-dark`.
    var variant: String { "iphone-\(language)-\(appearance)" }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipIf(Self.environment("MOMENTS_TOUR_LANGUAGE") == nil,
                      "The iPhone release tour runs only when asked for (ios.yml, suite tour)")
        // A stop that cannot be reached is recorded, not asserted, so the
        // rest of the group still gets its shots.
        continueAfterFailure = true
        shots = []
        stopped = []
        finishing = false
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
    }

    override func record(_ issue: XCTIssue) {
        print("TOUR-ISSUE \(variant) \(group): \(issue.compactDescription)")
        stopped.append(issue.compactDescription)
        super.record(issue)
    }

    override func tearDown() {
        if !group.isEmpty {
            if !finishing, let reason = stopped.last {
                shots.append(["id": "\(group)-99", "group": groupTitle, "title": "本组在此中断", "status": "missing", "note": reason])
            }
            let manifest: [String: Any] = ["language": variant, "group": group, "groupTitle": groupTitle, "shots": shots]
            if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) {
                let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
                attachment.name = "tour.\(variant).manifest.\(group)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        super.tearDown()
    }

    // MARK: For the page files

    /// Starts this file's group and opens the app in the tour's language.
    func begin(_ group: String, _ title: String, scenario: String? = nil, open link: String? = nil, more: [String] = []) {
        self.group = group
        groupTitle = title
        relaunch(scenario: scenario, open: link, more: more)
    }

    /// Opens the app again, in another state or on another page, within the
    /// same group.
    func relaunch(scenario: String? = nil, open link: String? = nil, more: [String] = []) {
        if app.state != .notRunning { app.terminate() }
        launch(scenario: scenario, open: link, language: language, more: more)
    }

    /// The whole screen as it is now.
    func shot(_ id: String, _ title: String) {
        settle(0.6)
        let name = "tour.\(variant).\(group)-\(id)"
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        shots.append(["id": "\(group)-\(id)", "group": groupTitle, "title": title, "status": "ok", "name": name])
    }

    /// A stop the tour could not reach, and why (in Chinese, for the
    /// overview image).
    func missing(_ id: String, _ title: String, _ reason: String) {
        print("TOUR-MISSING \(variant) \(group)-\(id) \(title): \(reason)")
        shots.append(["id": "\(group)-\(id)", "group": groupTitle, "title": title, "status": "missing", "note": reason])
    }

    /// Waits for `identifier`, then shoots; records the stop as missing
    /// with `reason` when it does not show.
    func shot(_ id: String, _ title: String, when identifier: String, else reason: String) {
        if find(identifier) != nil {
            shot(id, title)
        } else {
            missing(id, title, reason)
        }
    }

    /// Ends the group: every stop that could not be reached fails it now.
    func finish() {
        let gone: [String] = shots.filter { $0["status"] == "missing" }.map { "\($0["id"] ?? "") \($0["title"] ?? ""): \($0["note"] ?? "")" }
        finishing = true
        XCTAssertTrue(gone.isEmpty, "The iPhone tour could not reach: \(gone.joined(separator: "; "))")
    }

    private static func environment(_ key: String) -> String? {
        let value: String = ProcessInfo.processInfo.environment[key] ?? ""
        return value.isEmpty ? nil : value
    }
}
