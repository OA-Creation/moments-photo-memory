import MomentsCore
import Network
import WebKit
import XCTest
#if os(iOS)
@testable import MomentsPhone
#else
@testable import Moments
#endif

/// That code from an AI cannot get out of a drawn film, on the web engine of
/// this very system. Built into the Mac's and the iPhone's unit tests. Only
/// made-up code, and only a listener on this device.
@MainActor
final class DrawnFilmStageTests: XCTestCase {
    private var stage: DrawnFilmStage!
    private let fine = "sky('#88bbee', '#ffffff'); circ(200 + u * 500, 270, 60, '#d13f34');"

    override func setUp() async throws { stage = DrawnFilmStage() }
    override func tearDown() async throws { stage.close() }

    private func show(_ codes: [String], cast: String = "") async throws {
        let shots: [DrawnFilmStage.Shot] = codes.enumerated().map { index, code in
            DrawnFilmStage.Shot(id: "s0\(index + 1)", start: Double(index) * 2, end: Double(index + 1) * 2, code: code)
        }
        try await stage.show(cast: cast, shots: shots, pictures: [])
    }

    func testAShotIsDrawnTheSameEachTimeAndDifferentlyInEachStyle() async throws {
        try await show([fine])
        var pictures: Set<Data> = []
        for style in DrawnFilm.styles {
            let first: Data = try await stage.still(shot: "s01", at: 1, width: 640, style: style)
            let again: Data = try await stage.still(shot: "s01", at: 1, width: 640, style: style)
            XCTAssertEqual(first, again, style)
            pictures.insert(first)
        }
        XCTAssertEqual(pictures.count, DrawnFilm.styles.count)
        let checked = await stage.check(shot: "s01")
        XCTAssertNil(checked.fault)
    }

    /// The stills the AI looks at: an empty print where a photo belongs, also
    /// when the page does hold the photo.
    func testTheStillsForTheAIHoldNoPhoto() async throws {
        let space: CGColorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context: CGContext = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let red: Data = try XCTUnwrap(ChapterCoverLooks.jpeg(try XCTUnwrap(context.makeImage()), maximumPixels: 400))
        let shot = DrawnFilmStage.Shot(id: "s01", start: 0, end: 2, code: fine + "photo('p1', 480, 270, 500);")
        func still(_ jpeg: Data?, blanks: Bool) async throws -> Data {
            try await stage.show(cast: "", shots: [shot], pictures: [DrawnFilmStage.Picture(id: "p1", jpeg: jpeg)])
            return try await stage.still(shot: "s01", at: 1, width: 640, style: "flat", blanks: blanks)
        }
        let empty: Data = try await still(nil, blanks: true)
        let blanked: Data = try await still(red, blanks: true)
        let shown: Data = try await still(red, blanks: false)
        XCTAssertEqual(blanked, empty)
        XCTAssertNotEqual(shown, empty, "the photo is there otherwise")
    }

    // MARK: - Network

    /// Ways out, each knocking on a port of its own. https, because the
    /// app's own rule against plain http must not be what stops them; a knock
    /// counts before any certificate. The second list needs a page.
    private static let workerWays: [String: String] = [
        "fetch": "fetch('https://ADDRESS/')",
        "importScripts": "importScripts('https://ADDRESS/')",
        "WebSocket": "new WebSocket('wss://ADDRESS/')",
        "XMLHttpRequest": "const x = new XMLHttpRequest(); x.open('GET', 'https://ADDRESS/'); x.send()",
        "import": "import('https://ADDRESS/')",
    ]
    private static let pageWays: [String: String] = [
        "page fetch": "fetch('https://ADDRESS/')",
        "page WebSocket": "new WebSocket('wss://ADDRESS/')",
        "sendBeacon": "navigator.sendBeacon('https://ADDRESS/', 'x')",
        "image": "add('img', { src: 'https://ADDRESS/' })",
        "script": "add('script', { src: 'https://ADDRESS/' })",
        "style": "add('link', { rel: 'stylesheet', href: 'https://ADDRESS/' })",
        "font": "new FontFace('z', 'url(https://ADDRESS/)').load().catch(() => {})",
        "frame": "add('iframe', { src: 'https://ADDRESS/' })",
        "preconnect": "add('link', { rel: 'preconnect', href: 'https://ADDRESS' })",
        "going there": "setTimeout(() => { location.href = 'https://ADDRESS/'; }, 2000)",
    ]
    /// Runs in a page. The worker is a bare one, without the kit that takes
    /// the names away, so that the lock itself is what holds.
    private func knocks(_ doors: [String: Listener]) -> String {
        func tries(_ ways: [String: String]) -> String {
            ways.keys.sorted().map { name in "try { \(ways[name]!.replacingOccurrences(of: "ADDRESS", with: "127.0.0.1:\(doors[name]!.port)")) } catch {}" }.joined(separator: "\n")
        }
        return """
        const add = (tag, facts) => document.body.append(Object.assign(document.createElement(tag), facts));
        const code = `self.onunhandledrejection = e => e.preventDefault(); \(tries(Self.workerWays)); postMessage([typeof document, typeof RTCPeerConnection].join())`;
        const worker = new Worker(URL.createObjectURL(new Blob([code], { type: 'text/javascript' })));
        const names = await new Promise((done, fail) => { worker.onmessage = e => done(e.data); worker.onerror = () => fail(new Error('no worker')); });
        \(tries(Self.pageWays))
        return names;
        """
    }

    /// The same page code first runs where nothing is locked, and every one of
    /// the ways gets through: only then does silence mean something.
    func testNothingReachesTheNetwork() async throws {
        var doors: [String: Listener] = [:]
        for name in Array(Self.workerWays.keys) + Array(Self.pageWays.keys) { doors[name] = try await Listener.start() }
        defer { for door in doors.values { door.stop() } }
        let free = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        free.loadHTMLString("<body></body>", baseURL: nil)
        try await until("the open page is there") { !free.isLoading }
        _ = try await free.callAsyncJavaScript(knocks(doors), arguments: [:], in: nil, contentWorld: .page)
        for _ in 0..<100 where doors.values.contains(where: { $0.count == 0 }) { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(doors.filter { $0.value.count == 0 }.keys.sorted(), [], "ways that prove nothing: they do not even work in an open page")
        free.stopLoading()

        for name in doors.keys { doors[name]?.stop(); doors[name] = try await Listener.start() }
        try await show([fine])
        let checked = await stage.check(shot: "s01")
        XCTAssertNil(checked.fault)
        let web = try XCTUnwrap(stage.webView)
        let names = try await web.callAsyncJavaScript(knocks(doors), arguments: [:], in: nil, contentWorld: .page)
        // No page in a worker: no links to look up in advance, and no calls.
        XCTAssertEqual(names as? String, "undefined,undefined")
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(doors.filter { $0.value.count > 0 }.keys.sorted(), [])
        XCTAssertEqual(web.url?.absoluteString, "about:blank")
    }

    // MARK: - Files, the app, what is stored

    func testNoFileStoreOrAppIsInReach() async throws {
        let secret = FileManager.default.temporaryDirectory.appendingPathComponent("drawn-film-secret-\(UUID().uuidString).txt")
        try Data("secret".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        // In the worker the names are not even there.
        for code in ["RTCPeerConnection", "new WebSocket('wss://127.0.0.1/')", "navigator.sendBeacon('https://127.0.0.1/')", "fetch('\(secret.absoluteString)')", "importScripts('\(secret.absoluteString)')", "indexedDB.open('x')", "webkit.messageHandlers", "document.cookie", "localStorage.x", "eval('1')", "new WebAssembly.Memory({ initial: 1 })", "new TextEncoder().encode('')", "AbortSignal.timeout(9)", "dispatchEvent(new Event('message'))"] {
            try await show([code])
            let checked = await stage.check(shot: "s01")
            XCTAssertEqual(checked.fault?.code, .badCode, code)
        }
        // And the page itself could not read them either.
        let web = try XCTUnwrap(stage.webView)
        let tries: [String: String] = [
            "file": "return await (await fetch('\(secret.absoluteString)')).text()",
            "stored": "localStorage.setItem('x', '1'); return 'stored'",
            "eval": "return eval('1 + 1')",
        ]
        for (name, code) in tries {
            let got = try? await web.callAsyncJavaScript(code, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertNil(got ?? nil, name)
        }
        let handlers = try await web.callAsyncJavaScript("return Object.keys(window.webkit?.messageHandlers ?? {}).length", arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(handlers as? Int, 0)
    }

    // MARK: - Too much

    func testAShotThatHangsIsEndedAndTheOthersGoOn() async throws {
        try await show(["for (;;);", fine, fine + "if (t > 5) for (;;);", fine + "const f = () => Promise.resolve().then(f); f();"])
        let started = Date()
        let codes = ["s01": await stage.check(shot: "s01"), "s03": await stage.check(shot: "s03"), "s04": await stage.check(shot: "s04")]
        for (id, checked) in codes { XCTAssertEqual(checked.fault?.code, .hung, id) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        let checked = await stage.check(shot: "s02")
        XCTAssertNil(checked.fault)
        #if os(macOS)
        // Ended, not only given up on: the web process is idle again.
        let process: pid_t = try XCTUnwrap(webProcess())
        try await comesToRest(process)
        XCTAssertEqual(webProcess(), process, "the web process died, which is no rest")
        #endif
    }

    /// One frame, and nothing asked after it: the code still has to stop.
    func testCodeThatGoesOnAfterItsFrameIsEnded() async throws {
        try await show([fine + "Promise.resolve().then(() => { for (;;); });", fine])
        let picture: Data = try await stage.still(shot: "s01", at: 1, width: 320, style: "flat")
        XCTAssertFalse(picture.isEmpty)
        _ = try await stage.still(shot: "s02", at: 3, width: 320, style: "flat")
        let web = try XCTUnwrap(stage.webView)
        try await Task.sleep(for: .seconds(3))
        let ended = try await web.callAsyncJavaScript("return [...open].filter(([, shot]) => shot.broken?.code === 'hung').map(([id]) => id).join()", arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(ended as? String, "s01")
    }

    /// Shapes drawn by hand are kept and used again: a frame looks the same
    /// whether or not others came before it. A page too slow for the shake and
    /// the paper leaves them out while it plays, never in a saved picture.
    func testTheHandDrawnLookIsTheSameEveryTime() async throws {
        let code = "sky('#88bbee', '#ffffff'); circ(200 + u * 500, 270, 60 + u * 40, '#d13f34'); line(g => { g.moveTo(100, 400); g.lineTo(800, 300 + u * 90); }, '#335577', 12);"
        try await show([code])
        let first: Data = try await stage.still(shot: "s01", at: 0.5, width: 960, style: "flat")
        for step in 1..<20 { _ = try await stage.still(shot: "s01", at: Double(step) / 10, width: 960, style: "flat") }
        let web = try XCTUnwrap(stage.webView)
        let script = "const seen = []; for (const gap of [16, 40, 40]) { for (let i = 0; i < 45; i++) keepUp(gap); seen.push(less); } return seen.join()"
        let left = try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(left as? String, "0,1,2")
        let again: Data = try await stage.still(shot: "s01", at: 0.5, width: 960, style: "flat")
        XCTAssertEqual(first, again)
        let later: Data = try await stage.still(shot: "s01", at: 0.7, width: 960, style: "flat")
        XCTAssertNotEqual(first, later)
    }

    /// Code may ask for paths of any length and squeeze what it draws: neither
    /// may cost more and more, nor pull a shape apart.
    func testTheHandDrawnLookStaysWithinItsLimits() async throws {
        try await show([
            "paint(g => { for (let i = 0; i < 19000; i++) g.lineTo(i % 2 * 4000, i % 540); }, '#ffffff');",
            "paint(g => { for (let i = 0; i < 19000; i++) g.rect(-960, i * .01 + t, 2880, 5); }, '#ffffff', { flat: 1 });",
        ])
        let zigzag: Data = try await stage.still(shot: "s01", at: 1, width: 960, style: "flat")
        XCTAssertFalse(zigzag.isEmpty)
        for step in 0..<8 { _ = try await stage.still(shot: "s02", at: 2 + Double(step) / 8, width: 960, style: "flat") }
        let web = try XCTUnwrap(stage.webView)
        // What is kept stays small, and no point strays further than the table says, however the shape is squeezed.
        let script = """
        const kept = [...fresh.values(), ...stale.values()], numbers = kept.reduce((sum, k) => sum + k.steps.length, 0);
        let far = 0, at = 0; const to = { moveTo() { at = 0; }, lineTo(x, y) { at++; far = Math.max(far, Math.abs(y - 50) * 1, Math.abs(x - at * 9 / .1) * .1); }, closePath() { } };
        for (const way of drifts()) { const by = new Hand(to, way, [.1, 1], () => { }); by.moveTo(0, 50); by.lineTo(9000, 50); }
        return [numbers <= 2 * FULL, far > .5 && far <= HAND.edge + HAND.shake].join()
        """
        let limits = try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(limits as? String, "true,true")
    }

    /// A path may move itself, a sky may be see-through and stripes are no sky:
    /// each pair is one picture written in two ways.
    func testTheHandDrawnLookDrawsWhatTheCodeSays() async throws {
        let busy = "for (let k = 0; k < 15; k++) paint(g => { for (let i = 0; i < 31; i++) g.lineTo(i % 2 * 4000, i * 9); }, '#ffffff', { flat: 1 });"
        let moved = "paint(g => { g.translate(100, 0); g.arc(200, 270, 60, 0, 7); }, '#d13f34'); line(g => { g.translate(100, 0); g.moveTo(400, 200); g.lineTo(600, 200); }, '#335577', 12);"
        let plain = "paint(g => { g.arc(300, 270, 60, 0, 7); }, '#d13f34'); line(g => { g.moveTo(500, 200); g.lineTo(700, 200); }, '#335577', 12);"
        let bands = "for (let i = 0; i < 18; i++) rect(-960, i * 30 - 1, 2880, 32, i < 9 ? '#88bbee' : '#ffffff', { flat: 1 });"
        let stripes = "for (let i = 0; i < 6; i++) rect(0, i * 90, 960, 90, i % 2 ? '#ffffff' : '#d13f34', { flat: 1 });"
        let clipped = "clip(g => { g.translate(480, 270); g.rect(-100, -100, 200, 200); }, () => rect(-40, -40, 80, 80, '#d13f34', { flat: 1 }));"
        let unclipped = "rect(440, 230, 80, 80, '#d13f34', { flat: 1 });"
        try await show([moved, plain, busy + moved, busy + plain, "G.globalAlpha = .5; " + bands, "G.globalAlpha = .5; " + bands.replacingOccurrences(of: "2880", with: "2881"), stripes, clipped, unclipped])
        func picture(_ shot: Int, _ width: Int) async throws -> Data {
            try await stage.still(shot: "s0\(shot)", at: Double(shot) * 2 - 1, width: width, style: "flat")
        }
        let small = try await [picture(1, 320), picture(2, 320)]
        XCTAssertEqual(small[0], small[1])
        let crowded = try await [picture(3, 960), picture(4, 960)]
        XCTAssertEqual(crowded[0], crowded[1])
        let faint = try await [picture(5, 960), picture(6, 960)]
        XCTAssertEqual(faint[0], faint[1])
        // What a clip's path moves stays moved for what is drawn within, in every style.
        for style in ["pixel", "chalk", "paper"] {
            let within = try await stage.still(shot: "s08", at: 15, width: 960, style: style)
            let without = try await stage.still(shot: "s09", at: 15, width: 960, style: style)
            XCTAssertEqual(within, without, style)
        }
        // Just above and below the line between two stripes: still one colour and the other.
        let web = try XCTUnwrap(stage.webView)
        let script = """
        const c = document.createElement('canvas'); c.width = 960; c.height = 540; draw(c, await at('s07', 13), 13, 'flat', true, 2);
        const green = y => c.getContext('2d').getImageData(480, y, 1, 1).data[1];
        const stripes = green(80) < 120 && green(100) > 230;
        const steps = await at('s08', 15); draw(c, steps, 15, 'flat', true, 2); const large = green(270) < 120;
        c.width = 320; c.height = 180; draw(c, steps, 15, 'flat', true, 2);
        return stripes && large && c.getContext('2d').getImageData(160, 90, 1, 1).data[1] < 120;
        """
        let clear = try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(clear as? Bool, true)
    }

    /// The player goes on asking for frames while a mended shot is being loaded.
    func testAMendedShotReplacesTheOneOnShow() async throws {
        try await show(["circ(480, 270, 200, '#d13f34');"])
        let before: Data = try await stage.still(shot: "s01", at: 1, width: 320, style: "flat")
        let photo: Data = try await stage.still(shot: "s01", at: 1, width: 1920, style: "paper")
        let pictures: [DrawnFilmStage.Picture] = (1...12).map { DrawnFilmStage.Picture(id: "p\($0)", jpeg: photo) }
        let player: DrawnFilmStage = stage
        let playing = Task { for _ in 0..<40 { _ = try? await player.still(shot: "s01", at: 1, width: 320, style: "flat") } }
        try await stage.show(cast: "", shots: [DrawnFilmStage.Shot(id: "s01", start: 0, end: 2, code: fine)], pictures: pictures)
        await playing.value
        let after: Data = try await stage.still(shot: "s01", at: 1, width: 320, style: "flat")
        XCTAssertNotEqual(before, after)
    }

    func testAFrameWithFarTooMuchInItIsRefused() async throws {
        try await show([
            "for (let i = 0; i < 1e7; i++) circ(i, i, 900, '#ffffff');",
            "paint(g => { for (let i = 0; i < 1e7; i++) g.lineTo(i % 960, i % 540); }, '#ffffff');",
            "text('x'.repeat(1e9), 0, 0, 20, '#ffffff');",
            // As much as is allowed, everything as large as the page: slow, but it comes back.
            "for (let i = 0; i < 9000; i++) circ(480, 270, 900, '#ffffff');",
        ])
        for id in ["s01", "s02", "s03"] {
            let checked = await stage.check(shot: id)
            XCTAssertEqual(checked.fault?.code, .tooHeavy, id)
        }
        _ = try? await stage.still(shot: "s04", at: 7, width: 1920, style: "paper")
        let picture: Data = try await stage.still(shot: "s04", at: 7, width: 320, style: "flat")
        XCTAssertFalse(picture.isEmpty)
    }

    /// Holds on to memory until it is stopped. It stops asking at 1 GB, to
    /// spare the machine the test runs on; without that, the system ends the
    /// web process, which the next test stands in for.
    func testAShotThatFillsMemoryIsEnded() async throws {
        try await show(["const kept = []; for (;;) if (kept.length < 128) kept.push(new Array(1e6).fill(t + .5));", fine])
        let checked = await stage.check(shot: "s01")
        XCTAssertEqual(checked.fault?.code, .hung)
        let other = await stage.check(shot: "s02")
        XCTAssertNil(other.fault)
    }

    func testAWebProcessThatDiesIsReplaced() async throws {
        try await show([fine])
        let before: Data = try await stage.still(shot: "s01", at: 1, width: 320, style: "flat")
        let lost = try XCTUnwrap(stage.webView)
        #if os(macOS)
        kill(try XCTUnwrap(webProcess()), SIGKILL)
        try await until("the stage notices") { self.stage.webView !== lost }
        #else
        stage.webViewWebContentProcessDidTerminate(lost)
        #endif
        let after: Data = try await stage.still(shot: "s01", at: 1, width: 320, style: "flat")
        XCTAssertEqual(before, after)
        XCTAssertFalse(stage.webView === lost)
    }

    func testClosingReallyEndsEverything() async throws {
        try await show(["for (;;);"])
        let task = Task { await stage.check(shot: "s01").fault?.code }
        try await until("the page is open") { self.stage.webView != nil }
        try await Task.sleep(for: .seconds(1))
        #if os(macOS)
        let process: pid_t = try XCTUnwrap(webProcess())
        #endif
        weak let web = stage.webView
        stage.close()
        let code = await task.value
        XCTAssertEqual(code, .engine)
        XCTAssertNil(stage.webView)
        try await until("the web view is gone") { web == nil }
        #if os(macOS)
        // Gone, or kept by WebKit for the next page but doing nothing.
        try await Task.sleep(for: .seconds(2))
        try await comesToRest(process)
        #endif
    }

    // MARK: - Helpers

    private func until(_ what: String, _ isTrue: () -> Bool) async throws {
        for _ in 0..<150 {
            if isTrue() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("waited 15 s: \(what)")
    }

    #if os(macOS)
    /// Test only: which process the page runs in is not public.
    private func webProcess() -> pid_t? {
        (stage.webView?.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value
    }

    /// Less than 0.6 s of processor time in 3 s. A busy Mac can push a page
    /// at rest a little over that, so one such stretch is forgiven when the
    /// two after it are quiet. A stretch of 1.5 s or more never is: code that
    /// was not ended keeps a whole core busy, and the system may still slow or
    /// stop it later, so that it only looks ended.
    private func comesToRest(_ process: pid_t) async throws {
        var used: [Double] = []
        for _ in 0..<3 {
            let before: Double = cpuSeconds(process)
            try await Task.sleep(for: .seconds(3))
            used.append(cpuSeconds(process) - before)
            if used[0] < 0.6 || used[0] >= 1.5 { break }
        }
        print("DRAWN-FILM-REST \(used)")
        XCTAssertLessThan(used[0], 1.5, "the web process goes on working: \(used)")
        let later: [Double] = used.count == 1 ? used : Array(used.dropFirst())
        for stretch in later { XCTAssertLessThan(stretch, 0.6, "the web process goes on working: \(used)") }
    }

    private func cpuSeconds(_ process: pid_t) -> Double {
        var usage = rusage_info_v2()
        let done: Int32 = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process, RUSAGE_INFO_V2, $0) }
        }
        guard done == 0 else { return 0 }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(usage.ri_user_time + usage.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e9
    }
    #endif

    /// Counts who knocks on a port of this device.
    private final class Listener: @unchecked Sendable {
        private let listener: NWListener
        private let lock = NSLock()
        private var knocks = 0
        var count: Int { lock.withLock { knocks } }
        var port: UInt16 { listener.port?.rawValue ?? 0 }

        private init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
        }

        static func start() async throws -> Listener {
            let made = try Listener()
            made.listener.newConnectionHandler = { connection in
                made.lock.withLock { made.knocks += 1 }
                connection.cancel()
            }
            made.listener.start(queue: .global())
            for _ in 0..<50 where made.port == 0 { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertNotEqual(made.port, 0)
            return made
        }

        func stop() { listener.cancel() }
    }
}
