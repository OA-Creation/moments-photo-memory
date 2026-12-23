// high-risk: privacy: runs code an AI wrote; what it may reach is decided here
import MomentsCore
import WebKit

/// Runs the code of a drawn film, which an AI wrote and nobody checked, shut
/// in on both apps the same way:
///
/// 1. Each shot runs in a web worker: no page, no app, only numbers out
///    (`DrawnFilmKit`). One that hangs is ended after a few seconds.
/// 2. The worker belongs to a page that may load nothing (`DrawnFilmCanvas.policy`),
///    in a web view that also blocks every address, keeps no data, opens
///    nothing and has no message handler.
/// 3. WebKit runs all of it in a process of its own that the system keeps
///    away from files, the keychain and the app's memory. When that process
///    dies or stops answering, the app goes on and starts another.
@MainActor
final class DrawnFilmStage: NSObject {
    struct Shot: Equatable, Sendable {
        var id: String
        var start: Double
        var end: Double
        var code: String
    }

    struct Check: Equatable, Sendable {
        var fault: DrawnFilmFault?
        /// How long the code takes for one frame, without colouring it.
        var medianMilliseconds = 0.0
        var worstMilliseconds = 0.0
    }

    /// How a stretch of playing went, once it stopped.
    struct Run: Equatable, Sendable {
        /// Where on the player's bar it stands now.
        var time: Double
        var frames = 0
        /// Between two frames that were shown.
        var medianMilliseconds = 0.0
        var worstMilliseconds = 0.0
        /// Frames that came more than two sixtieths of a second after the one before.
        var late = 0
        /// What the page left out to keep up: nothing, the shake (1), the paper too (2).
        var less = 0
    }

    private struct Answer: Decodable {
        struct Fault: Decodable { var code: String; var detail: String; var shot: String? }
        var time: Double?
        var frames: Int?
        var late: Int?
        var less: Int?
        var fault: Fault?
        var image: String?
        var median: Double?
        var worst: Double?
    }

    /// No page could be opened, which is nothing a shot did.
    struct NoPage: Error {}

    struct Picture: Equatable, Sendable { var id: String; var jpeg: Data? }

    private struct Content { var cast: String; var shots: [Shot]; var pictures: [Picture] }

    /// The page, once something was asked for; a new one after it was lost.
    private(set) var webView: WKWebView? { didSet { pageChanged?(webView) } }
    /// Told of each new page, and with nil when one is gone.
    var pageChanged: ((WKWebView?) -> Void)?
    private var opening: Task<WKWebView, any Error>?
    private var loaded: CheckedContinuation<Void, any Error>?
    private var mayNavigate = false
    /// What is on show; nil once closed.
    private var content: Content?
    private var asked: [Waiting] = []

    /// Also while it plays, when a film grew: what stays the same goes on.
    /// - Parameter pictures: in the film's order; nil draws an empty print.
    func show(cast: String, shots: [Shot], pictures: [Picture]) async throws {
        let isSamePictures: Bool = content?.pictures == pictures
        content = Content(cast: cast, shots: shots, pictures: pictures)
        guard let opening else { return }
        try await load(into: try await opening.value, withPictures: !isSamePictures)
    }

    /// Draws the film as it stands at a moment and, if it plays, goes on until
    /// it ends or anything else is asked for.
    /// - Parameters:
    ///   - calm: one picture for each shot instead of movement.
    ///   - isWanted: asked once the page is there; opening it can take a second, and someone may have paused.
    func roll(_ spans: [DrawnFilmTimeline.Span], from time: Double, style: String, plays: Bool, calm: Bool, isWanted: () -> Bool) async throws -> Run {
        let web: WKWebView
        do { web = try await page() } catch { throw NoPage() }
        guard isWanted() else { throw CancellationError() }
        let list: [[String: Any]] = spans.map { ["id": $0.segment.id, "start": $0.start, "end": $0.end, "from": $0.segment.start] }
        // No time limit of its own: `now()` finds out when the page hangs.
        let answer: Answer = try await ask(web, "roll", ["spans": list, "time": time, "style": style, "plays": plays, "calm": calm], about: nil, within: nil)
        return Run(time: answer.time ?? time, frames: answer.frames ?? 0, medianMilliseconds: answer.median ?? 0, worstMilliseconds: answer.worst ?? 0, late: answer.late ?? 0, less: answer.less ?? 0)
    }

    /// Where it stands while it plays; nil without a page.
    func now() async -> Double? { await time(asking: "now") }

    /// Stops playing and says where.
    func rest() async -> Double? { await time(asking: "rest") }

    private func time(asking name: String) async -> Double? {
        guard let webView, loaded == nil else { return nil }
        let answer: Answer? = try? await ask(webView, name, [:], about: nil, within: 15)
        return answer?.time
    }

    /// One moment of the film as a JPEG, whatever is playing.
    /// - Parameters:
    ///   - blanks: empty prints instead of the photos.
    ///   - passing: a frame of a video, drawn faster; the same moment may differ by a trace nobody sees.
    func still(shot id: String, at time: Double, width: Int, style: String, blanks: Bool = false, passing: Bool = false) async throws -> Data {
        let asked: [String: Any] = ["id": id, "t": time, "width": width, "style": style, "blanks": blanks, "passing": passing]
        let answer: Answer = try await ask("still", asked, about: id)
        guard let comma = answer.image?.firstIndex(of: ","), let text = answer.image?[comma...].dropFirst(), let data = Data(base64Encoded: String(text)) else {
            throw DrawnFilmFault(.engine, segment: id, detail: "no picture came back")
        }
        return data
    }

    /// Runs a shot from end to end before it is kept.
    func check(shot id: String, every step: Double = 0.1) async -> Check {
        for attempt in 1...2 {
            do {
                let answer: Answer = try await ask("check", ["id": id, "every": step], about: id, within: 60)
                return Check(medianMilliseconds: answer.median ?? 0, worstMilliseconds: answer.worst ?? 0)
            } catch {
                let fault: DrawnFilmFault = (error as? DrawnFilmFault) ?? DrawnFilmFault(.engine, segment: id)
                if fault.code != .engine || content == nil { return Check(fault: fault) }
                if attempt == 2, error is NoPage { return Check(fault: fault) }
                // Twice with a fresh process is no accident: it is the shot.
                if attempt == 2 { return Check(fault: DrawnFilmFault(.tooHeavy, segment: id, detail: "the web process ended or stopped answering")) }
            }
        }
        return Check()
    }

    /// Ends the page, its workers and its process for good; `show` starts anew.
    func close() {
        content = nil
        drop()
    }

    /// Lets go of a page that died or hangs. The next question starts another.
    private func drop() {
        opening?.cancel()
        opening = nil
        loaded?.resume(throwing: DrawnFilmFault(.engine, detail: "the page was closed"))
        loaded = nil
        // Its workers end now, whoever still holds the page.
        webView?.callAsyncJavaScript("return await stage.close()", arguments: [:], in: nil, in: .page)
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        let waiting: [Waiting] = asked
        asked = []
        for one in waiting { one.finish(nil) }
    }

    // MARK: - Asking the page

    private func ask(_ name: String, _ argument: [String: Any], about segment: String?, within seconds: Double? = 20) async throws -> Answer {
        let web: WKWebView
        do { web = try await page() } catch { throw NoPage() }
        return try await ask(web, name, argument, about: segment, within: seconds)
    }

    private func ask(_ web: WKWebView, _ name: String, _ argument: [String: Any], about segment: String?, within seconds: Double?) async throws -> Answer {
        let waiting = Waiting()
        asked.append(waiting)
        let text: String? = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            waiting.continuation = continuation
            web.callAsyncJavaScript("return await stage.\(name)(asked)", arguments: ["asked": argument], in: nil, in: .page) { result in
                waiting.finish((try? result.get()) as? String)
            }
            guard let seconds else { return }
            waiting.limit = Task {
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { waiting.finish(nil) }
            }
        }
        asked.removeAll { $0 === waiting }
        guard let text, let answer = try? JSONDecoder().decode(Answer.self, from: Data(text.utf8)) else {
            if webView === web { drop() }
            throw DrawnFilmFault(.engine, segment: segment, detail: "the page stopped answering")
        }
        if let fault = answer.fault {
            throw DrawnFilmFault(DrawnFilmFault.Code(rawValue: fault.code) ?? .engine, segment: segment ?? fault.shot, detail: fault.detail)
        }
        return answer
    }

    /// Resumes once, whichever comes first: the answer or the time limit.
    @MainActor
    private final class Waiting {
        var continuation: CheckedContinuation<String?, Never>?
        var limit: Task<Void, Never>?

        func finish(_ text: String?) {
            limit?.cancel()
            continuation?.resume(returning: text)
            continuation = nil
        }
    }

    // MARK: - The page

    private func page() async throws -> WKWebView {
        if let opening { return try await opening.value }
        guard content != nil else { throw DrawnFilmFault(.engine, detail: "closed") }
        let task = Task { try await open() }
        opening = task
        do { return try await task.value } catch {
            if opening == task { drop() }
            throw error
        }
    }

    private func open() async throws -> WKWebView {
        let configuration: WKWebViewConfiguration = try await Self.configuration()
        try Task.checkCancellation()
        let web = QuietWebView(frame: CGRect(x: 0, y: 0, width: 960, height: 540), configuration: configuration)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.isInspectable = false
        webView = web
        mayNavigate = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            loaded = continuation
            // No base address: the page belongs to nobody, so there is
            // nothing stored that it could read.
            web.loadHTMLString(DrawnFilmCanvas.html(), baseURL: nil)
            Task { [weak self, weak web] in
                try? await Task.sleep(for: .seconds(20))
                if let self, let web, self.webView === web, self.loaded != nil { self.drop() }
            }
        }
        try await load(into: web, withPictures: true)
        return web
    }

    private func load(into web: WKWebView, withPictures: Bool) async throws {
        guard let content else { return }
        let shots: [[String: Any]] = content.shots.map { ["id": $0.id, "start": $0.start, "end": $0.end, "code": $0.code] }
        let pictures: [[String: Any]] = content.pictures.map { picture in
            ["id": picture.id, "data": picture.jpeg.map { "data:image/jpeg;base64," + $0.base64EncodedString() } ?? ""]
        }
        _ = try await ask(web, "load", ["cast": content.cast, "shots": shots, "pictures": withPictures ? pictures : NSNull()], about: nil, within: 20)
    }

    static func configuration() async throws -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Stills are drawn while the page is in no window.
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.userContentController.add(try await blockList())
        return configuration
    }

    private static var blocking: WKContentRuleList?

    /// Every address there is, also for the page itself. Without the list no film runs.
    private static func blockList() async throws -> WKContentRuleList {
        if let blocking { return blocking }
        let addresses: [String] = ["^https?:", "^wss?:", "^ftp:", "^file:"]
        let rules: String = addresses.map { #"{"trigger":{"url-filter":"\#($0)"},"action":{"type":"block"}}"# }.joined(separator: ",")
        let folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("DrawnFilmRules", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: folder),
              let list = try await store.compileContentRuleList(forIdentifier: "nothing", encodedContentRuleList: "[\(rules)]") else {
            throw DrawnFilmFault(.engine, detail: "the block list cannot be made")
        }
        blocking = list
        return list
    }
}

extension DrawnFilmStage: WKNavigationDelegate, WKUIDelegate {
    /// Only the one page the stage opens itself.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let isOwn: Bool = mayNavigate && navigationAction.targetFrame?.isMainFrame == true && navigationAction.request.url?.absoluteString == "about:blank"
        mayNavigate = false
        return isOwn ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded?.resume()
        loaded = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { drop() }

    /// Out of memory, or it crashed: the next question starts a new one.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView { drop() }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
}

/// A picture, not a web page: it takes no clicks, keys or drags.
private final class QuietWebView: WKWebView {
    #if os(macOS)
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #else
    override var canBecomeFirstResponder: Bool { false }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    #endif
}
