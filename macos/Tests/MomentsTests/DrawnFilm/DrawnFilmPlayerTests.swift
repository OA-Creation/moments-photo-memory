import MomentsCore
import WebKit
import XCTest
#if os(iOS)
@testable import MomentsPhone
#else
@testable import Moments
#endif

/// Playing a drawn film, on both apps. In no window, so frames come slowly;
/// `testHowSmoothlyATrialFilmPlays` is the one that measures.
@MainActor
final class DrawnFilmPlayerTests: XCTestCase {
    private var reel = DrawnFilmPlayer.Reel(film: DrawnFilm(title: "Test"), cast: "", codes: [:], pictures: [])
    private var player: DrawnFilmPlayer!
    private let fine = "sky('#88bbee', '#ffffff'); circ(200 + u * 500, 270, 60, '#d13f34');"

    override func setUp() async throws {
        player = DrawnFilmPlayer { [unowned self] in self.reel }
    }
    override func tearDown() async throws { player.close() }

    /// Each shot half a second long.
    private func draw(_ codes: String?...) {
        for code in codes {
            let count: Int = reel.film.segments.count
            var segment = DrawnFilm.Segment(id: "s0\(count + 1)", title: "", start: Double(count) / 2, end: Double(count + 1) / 2)
            if let code {
                segment.state = .ready
                segment.rev = 1
                segment.sha256 = "\(count)"
                reel.codes[segment.id] = code
            }
            reel.film.segments.append(segment)
        }
    }

    func testItPlaysWhatThereIsWaitsForMoreAndLeavesOutABrokenShot() async throws {
        draw(fine, "nope()", fine, nil)
        await player.refresh()
        XCTAssertEqual(player.timeline.seconds, 1.5)
        player.play()
        try await until("it waits") { self.player.isWaiting }
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.timeline.spans.map(\.segment.id), ["s01", "s03"])
        XCTAssertEqual(player.time, 1)

        reel.film.segments[3].state = .ready
        reel.film.segments[3].rev = 1
        reel.film.segments[3].sha256 = "new"
        reel.codes["s04"] = fine
        reel.film.state = .done
        await player.refresh()
        try await until("it ends") { !self.player.isPlaying }
        XCTAssertFalse(player.isWaiting)
        XCTAssertEqual(player.time, 1.5)

        // Drawn anew, the broken one has its place again; and from the end it plays from the start.
        reel.film.segments[1].sha256 = "better"
        reel.codes["s02"] = fine
        await player.refresh()
        XCTAssertEqual(player.timeline.seconds, 2)
        player.seek(to: 9)
        XCTAssertEqual(player.time, 2)
        player.play()
        XCTAssertEqual(player.time, 0)
    }

    func testPausingSeekingAndSmallPictures() async throws {
        draw(fine, fine, fine, fine)
        reel.film.state = .done
        await player.refresh()
        player.play()
        try await until("it moves") { self.player.time > 0.2 }
        player.pause()
        XCTAssertFalse(player.isPlaying)
        try await Task.sleep(for: .milliseconds(500))
        let stopped: Double = player.time
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(player.time, stopped)
        player.seek(to: 1.7)
        async let first = player.picture(part: "s01", style: "flat", width: 320)
        async let second = player.picture(part: "s04", style: "chalk", width: 160)
        let (flat, chalk) = await (first, second)
        XCTAssertEqual(flat?.width, 320)
        XCTAssertEqual(chalk?.height, 90)
        let missing = await player.picture(part: "s09", style: "flat", width: 320)
        XCTAssertNil(missing)
        XCTAssertEqual(player.time, 1.7)
    }

    func testPausingWhileThePageOpensHolds() async throws {
        draw(fine, fine, fine, fine)
        reel.film.state = .done
        await player.refresh()
        player.play()
        try await Task.sleep(for: .milliseconds(20))
        player.pause()
        try await Task.sleep(for: .seconds(2))
        let first: Double? = await player.stage.now()
        try await Task.sleep(for: .milliseconds(500))
        let second: Double? = await player.stage.now()
        XCTAssertEqual(first, second)
        player.showPicture()
        try await until("the picture is there") { self.player.hasPicture }
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.cannotShow)
    }

    func testPlayAfterAnotherWindowClosedItReadsTheFilmAgain() async throws {
        draw(fine, fine)
        reel.film.state = .done
        await player.refresh()
        player.close()
        player.play()
        try await until("it moves") { self.player.hasPicture && self.player.time > 0.2 }
    }

    /// The maker's status changes more often than the film does.
    func testAShotIsNotMissedWhenTheFilmIsReadTwice() async throws {
        draw(fine)
        await player.refresh()
        try await Task.sleep(for: .milliseconds(20))
        draw(fine)
        let first = Task { await player.refresh() }
        try await Task.sleep(for: .milliseconds(20))
        await player.refresh()
        await first.value
        XCTAssertEqual(player.timeline.spans.count, 2)
    }

    func testPhotosThatComeInWhileItPlaysLeaveNoShotOut() async throws {
        draw(fine, fine, fine, fine, fine, fine)
        await player.refresh()
        let photo: Data = try await player.stage.still(shot: "s01", at: 0.2, width: 1920, style: "paper")
        player.play()
        try await until("it moves") { self.player.time > 0.2 }
        for id in reel.codes.keys { reel.codes[id] = fine + "photo('p1', 300, 300, 200);" }
        reel.pictures = (1...12).map { DrawnFilmStage.Picture(id: "p\($0)", jpeg: photo) }
        await player.refresh()
        try await until("it waits at the end") { self.player.isWaiting }
        XCTAssertEqual(player.timeline.spans.count, 6)
    }

    func testSmallPicturesAskedForAtOnceShareOneReading() async throws {
        draw(fine, fine, fine)
        var count = 0
        let slow = DrawnFilmPlayer { [unowned self] in
            count += 1
            try? await Task.sleep(for: .milliseconds(100))
            return self.reel
        }
        defer { slow.close() }
        async let first = slow.picture(part: "s01", style: "flat", width: 160)
        async let second = slow.picture(part: "s02", style: "flat", width: 160)
        async let third = slow.picture(part: "s03", style: "flat", width: 160)
        let widths: [Int?] = await [first?.width, second?.width, third?.width]
        XCTAssertEqual(widths, [160, 160, 160])
        XCTAssertEqual(count, 1)
    }

    /// The strip asks for a new shot's picture at the moment the player starts
    /// to read the film again, or even before.
    func testASmallPictureWaitsForAShotThatIsNotReadYet() async throws {
        draw(fine)
        let slow = DrawnFilmPlayer { [unowned self] in
            try? await Task.sleep(for: .milliseconds(100))
            return self.reel
        }
        defer { slow.close() }
        await slow.refresh()

        draw(fine)
        let reading = Task { await slow.refresh() }
        let during: CGImage? = await slow.picture(part: "s02", style: "flat", width: 160)
        await reading.value
        XCTAssertEqual(during?.width, 160)

        draw(fine)
        async let before = slow.picture(part: "s03", style: "flat", width: 160)
        try await Task.sleep(for: .milliseconds(20))
        await slow.refresh()
        let width: Int? = await before?.width
        XCTAssertEqual(width, 160)
        XCTAssertEqual(slow.timeline.spans.count, 3)
    }

    func testALostPageComesBackPlayingAndStandingStill() async throws {
        draw(fine, fine, fine, fine)
        reel.film.state = .done
        await player.refresh()
        player.play()
        try await until("it moves") { self.player.time > 0.2 }
        for isPlaying in [true, false] {
            if !isPlaying { try await until("it ends") { !self.player.isPlaying } }
            let lost = try XCTUnwrap(player.stage.webView)
            player.stage.webViewWebContentProcessDidTerminate(lost)
            try await until("another page") { self.player.stage.webView != nil && self.player.stage.webView !== lost }
        }
        XCTAssertEqual(player.time, 2)
        XCTAssertEqual(player.timeline.spans.count, 4)
    }

    /// How a real film plays, in a window: only where one may open (a
    /// simulator, a virtual machine) and only when asked, with a trial film
    /// that is not in the repository. Asserts nothing about speed; it reports.
    func testHowSmoothlyATrialFilmPlays() async throws {
        try readTrial()
        await player.refresh()
        try await until("the page is there") { self.player.stage.webView != nil }
        let page = try XCTUnwrap(player.stage.webView)
        #if os(iOS)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.isHidden = false
        page.frame = CGRect(x: 0, y: 100, width: window.bounds.width, height: window.bounds.width * 9 / 16)
        window.addSubview(page)
        #else
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page
        window.orderFrontRegardless()
        defer { window.close() }
        #endif
        var report: [String] = []
        for style in DrawnFilm.styles {
            reel.film.style.base = style
            await player.refresh()
            player.play()
            for _ in 0..<1200 where player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
            let run = try XCTUnwrap(player.lastRun)
            XCTAssertEqual(player.timeline.spans.count, reel.codes.count, "every shot was drawn")
            report.append("\(style): \(run.frames) frames in \(player.timeline.seconds) s, median \(run.medianMilliseconds) ms, worst \(run.worstMilliseconds) ms, \(run.late) over 34 ms, left out \(run.less)")
        }
        print("DRAWN FILM\n" + report.joined(separator: "\n"))
        add(XCTAttachment(string: report.joined(separator: "\n")))
    }

    /// Measuring only, and only with `DRAWN_FILM_TRIAL`: takes the longest gaps between two frames
    /// apart into drawing, the shot's code and waiting for the system, and plays `paper` with and
    /// without `flat` before it.
    func testWhereALateFrameComesFrom() async throws {
        try readTrial()
        let probe = #"""
window.probe = { rows: [], shapes: 0 };
const P = window.probe, wasDraw = draw, wasFrame = Shot.prototype.frame, wasPath = window.Path2D, wasRaf = window.requestAnimationFrame.bind(window);
let code = 0, asked = 0, came = 0, stampOf = 0, flips = 0, old = stale;
window.Path2D = class extends wasPath { constructor(...a) { super(...a); P.shapes++; } };
window.requestAnimationFrame = f => { asked = performance.now(); return wasRaf(at => { came = performance.now(); stampOf = at; f(at); }); };
Shot.prototype.frame = async function (...a) { const from = performance.now(); try { return await wasFrame.apply(this, a); } finally { code = performance.now() - from; } };
draw = (canvas, made, t, style, ...rest) => {
  const from = performance.now(), shapes = P.shapes, had = !!grain, paper = sheet;
  wasDraw(canvas, made, t, style, ...rest); const to = performance.now();
  if (canvas !== screen) return;
  if (stale !== old) { old = stale; flips++; }
  // One row a frame: film time, when drawing began and ended, the code's time, when the last animation frame was asked for and came, new shapes, what was made.
  P.rows.push([t, from, to, code, asked, came, stampOf, P.shapes - shapes, (had || !grain ? '' : 'grain ') + (paper === sheet ? '' : 'sheet ') + (flips ? 'cacheTurned ' : '') + ([...open.values()].some(w => w.busy) ? 'nextShotWarming ' : ''), canvas.width]); flips = 0;
};
return typeof draw;
"""#
        let read = #"""
const P = window.probe, r = P.rows, out = [], n = x => x.toFixed(1); P.rows = [];
let points = 0, shapes = 0; for (const m of [fresh, stale]) for (const k of m.values()) { points += k.points; shapes++; }
const gaps = r.slice(1).map((b, i) => [b[1] - r[i][1], r[i], b, i]).filter(g => g[1][0] <= g[2][0]);
out.push(`GAPS ${label} frames=${r.length} width=${r.length && r[0][9]} over34=${gaps.filter(g => g[0] > 34).length} kept=${shapes} shapes ${points} numbers, first frame drawn in ${r.length ? n(r[0][2] - r[0][1]) : '-'} ms ${r.length ? r[0][8] : ''}`);
// The longest five, so that a run without a late one can be compared too.
for (const [gap, a, b, i] of gaps.sort((x, y) => y[0] - x[0]).slice(0, 5)) {
  const askedFor = b[4], came = b[5], isFrame = came >= askedFor && came <= b[1];
  out.push(`GAP ${label} #${i + 1} film=${a[0].toFixed(3)}s gap=${n(gap)} draw=${n(a[2] - a[1])} toAsk=${n(askedFor - a[2])} wait=${isFrame ? n(came - askedFor) : 'none within 100'} code=${n(b[3])} afterFrame=${isFrame ? n(b[1] - came) : '-'} behindScreen=${isFrame ? n(came - b[6]) : '-'} newShapes=${a[7]} made=${a[8] || '-'}`);
}
return out.join('\n');
"""#
        // Each line starts with a page of its own. "rest": 3 s pass; "clear": what flat kept is let go, then 3 s pass.
        let plans: [[String]] = [["flat", "paper", "paper"], ["paper", "paper"], ["flat", "rest", "paper"], ["flat", "clear", "paper"], ["pixel", "paper"]]
        for (number, plan) in plans.enumerated() {
            player.close()
            player = DrawnFilmPlayer { [unowned self] in self.reel }
            reel.film.style.base = plan[0]
            await player.refresh()
            try await until("the page is there") { self.player.stage.webView != nil }
            let page = try XCTUnwrap(player.stage.webView)
        #if os(iOS)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.isHidden = false
            page.frame = CGRect(x: 0, y: 100, width: window.bounds.width, height: window.bounds.width * 9 / 16)
            window.addSubview(page)
        #else
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = page
            window.orderFrontRegardless()
            defer { window.close() }
        #endif
            // The web view is there before its page is: only a page that answers can be measured.
            var isLoaded = false
            for _ in 0..<200 where !isLoaded {
                isLoaded = await player.stage.now() != nil
                if !isLoaded { try await Task.sleep(for: .milliseconds(100)) }
            }
            XCTAssertTrue(isLoaded, "waited 20 s for the page")
            _ = try await page.callAsyncJavaScript(probe, arguments: [:], in: nil, contentWorld: .page)
            var before: [String] = []
            for step in plan {
                if step == "rest" || step == "clear" {
                    if step == "clear" { _ = try await page.callAsyncJavaScript("fresh = new Map(); stale = new Map(); points = 0; return 1", arguments: [:], in: nil, contentWorld: .page) }
                    try await Task.sleep(for: .seconds(3))
                } else {
                    reel.film.style.base = step
                    await player.refresh()
                    player.play()
                    for _ in 0..<1200 where player.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
                    let label: String = "\(number + 1):" + (before + [step]).joined(separator: ">")
                    let said = try await page.callAsyncJavaScript(read, arguments: ["label": label], in: nil, contentWorld: .page)
                    print(said as? String ?? "GAPS \(label) nothing came back")
                }
                before.append(step)
            }
        }
    }

    /// The film that `DRAWN_FILM_TRIAL` names, ready to play.
    private func readTrial() throws {
        guard let path = ProcessInfo.processInfo.environment["DRAWN_FILM_TRIAL"] else { throw XCTSkip("set DRAWN_FILM_TRIAL") }
        struct Head: Decodable { var start: Double; var end: Double }
        let pieces: [String] = try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: "\n//# ")
        reel.film.state = .done
        for piece in pieces {
            let lines = piece.split(separator: "\n", maxSplits: 1).map(String.init)
            guard lines.count == 2 else { continue }
            if lines[0].hasPrefix("cast") { reel.cast = lines[1] }
            guard lines[0].hasPrefix("shot ") else { continue }
            let head = try JSONDecoder().decode(Head.self, from: Data(lines[0].dropFirst(5).utf8))
            draw(lines[1])
            reel.film.segments[reel.film.segments.count - 1].start = head.start
            reel.film.segments[reel.film.segments.count - 1].end = head.end
        }
        reel.pictures = (1...24).map { DrawnFilmStage.Picture(id: String(format: "p%02d", $0), jpeg: nil) }
    }

    private func until(_ what: String, _ isTrue: () -> Bool) async throws {
        for _ in 0..<200 {
            if isTrue() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("waited 20 s: \(what)")
    }
}
