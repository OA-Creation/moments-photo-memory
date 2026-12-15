#if DEBUG
import AppKit
import Foundation
import QuartzCore
import SwiftUI

/// UI-test and local-profiling telemetry for Mac photo viewer open/close
/// transitions (active when `-MomentsUITestForceMotion` or
/// `-MomentsUITestViewerOpenLog <path>` is passed).
///
/// Mirrors `PinchFrameClock`: records `CADisplayLink` display-frame gaps,
/// `CFRunLoopObserver` main-thread work stretches (stalls), flight duration
/// from open to landing, and `MacHeroCompositor` retarget count so UI tests
/// can assert frame smoothness and catch mid-flight restarts automatically.
@MainActor
final class ViewerOpenMetrics {
    static let shared = ViewerOpenMetrics()

    struct Summary: Equatable {
        var sequence: Int = 0
        var kind: String = "NONE"
        var maxFrameMs: Double = 0
        var maxStallMs: Double = 0
        var openToLandMs: Double = 0
        var retargetCount: Int = 0
        var photoMovedCount: Int = 0
        var frameCount: Int = 0

        /// Machine-readable string published on `debug.viewerOpenMetrics`.
        var formatted: String {
            String(
                format: "seq=%d kind=%@ maxFrame=%.1f maxStall=%.1f land=%.1f retargets=%d photoMoved=%d frames=%d",
                sequence, kind, maxFrameMs, maxStallMs, openToLandMs, retargetCount, photoMovedCount, frameCount
            )
        }
    }

    private static let logPath: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-MomentsUITestViewerOpenLog"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()

    static var isEnabled: Bool {
        ViewerFlight.forcesMotion || logPath != nil
    }

    private(set) var lastSummary = Summary()
    private(set) var lastOpenSummary: Summary?

    private var activeKind: String?
    private var sessionID = 0
    private var startedAt: CFTimeInterval = 0
    private var startedAtUptime: Double = 0
    private var link: CADisplayLink?
    private var linkTarget: Target?
    private var observer: CFRunLoopObserver?
    private var lastFrameTS: CFTimeInterval = 0
    private var frameGapsMs: [Double] = []
    private var lastStepTS: CFTimeInterval = 0
    private var lastActivity: CFRunLoopActivity = .entry
    private var maxStallSec: CFTimeInterval = 0
    private var stalls: [(startMs: Double, durMs: Double)] = []
    private var events: [String] = []
    private var retargetCount = 0
    private var photoMovedCount = 0
    private var landedAtMs: Double?
    private var finishTask: Task<Void, Never>?

    func begin(_ kind: String, detail: String = "") {
        guard Self.isEnabled else { return }
        if activeKind != nil {
            finish(reason: "preempted")
        }
        sessionID += 1
        activeKind = kind
        startedAt = CACurrentMediaTime()
        startedAtUptime = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000.0
        frameGapsMs = []
        stalls = []
        events = []
        retargetCount = 0
        photoMovedCount = 0
        landedAtMs = nil
        lastFrameTS = 0
        lastStepTS = startedAt
        lastActivity = .entry
        maxStallSec = 0

        note("BEGIN \(kind) \(detail)")

        if let view = NSApp.mainWindow?.contentView ?? NSApp.windows.first?.contentView {
            let target = Target(owner: self)
            let dl = view.displayLink(target: target, selector: #selector(Target.tick(_:)))
            dl.add(to: .main, forMode: .common)
            linkTarget = target
            link = dl
        }

        // Exact same run-loop work stretch measurement as PinchFrameClock:
        // measures every non-sleeping activity span including Core Animation commit.
        let obs = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.allActivities.rawValue, true, CFIndex.max
        ) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.observe(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        observer = obs

        finishTask?.cancel()
        let capturedID = sessionID
        finishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.sessionID == capturedID, self.activeKind != nil else { return }
            self.finish(reason: "timeout1200ms")
        }
    }

    func note(_ message: String) {
        guard Self.isEnabled, activeKind != nil, Self.logPath != nil else { return }
        let ms = (CACurrentMediaTime() - startedAt) * 1000
        events.append(String(format: "[+%6.1fms] %@", ms, message))
    }

    func recordPhotoMoved(_ rect: CGRect) {
        guard Self.isEnabled, activeKind != nil else { return }
        photoMovedCount += 1
        if Self.logPath != nil {
            note(String(format: "photoMoved #%d (%.1f,%.1f %.1fx%.1f)", photoMovedCount, rect.minX, rect.minY, rect.width, rect.height))
        }
    }

    func recordAnimateHero(legID: Int, dtMs: Double, useLivePres: Bool, fromW: CGFloat, toW: CGFloat, target: CGRect, settlingDuration: CFTimeInterval) {
        guard Self.isEnabled, activeKind != nil else { return }
        retargetCount += 1
        if Self.logPath != nil {
            note(String(format: "animateHero #%d leg=%d dt=%.1fms useLivePres=%@ fromW=%.1f->toW=%.1f target=(%.1f,%.1f %.1fx%.1f) settle=%.0fms",
                        retargetCount, legID, dtMs, useLivePres ? "true" : "false", fromW, toW,
                        target.minX, target.minY, target.width, target.height, settlingDuration * 1000))
        }
    }

    func recordLanded(closing: Bool) {
        guard Self.isEnabled, activeKind != nil else { return }
        let ms = (CACurrentMediaTime() - startedAt) * 1000
        landedAtMs = ms
        note(String(format: "LANDED closing=%@ at %.1fms", closing ? "true" : "false", ms))
        let capturedID = sessionID
        finishTask?.cancel()
        finishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.sessionID == capturedID, self.activeKind != nil else { return }
            self.finish(reason: "settled")
        }
    }

    private func observe(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if lastActivity != .beforeWaiting {
            let span = now - lastStepTS
            if span > maxStallSec { maxStallSec = span }
            if Self.logPath != nil, span * 1000 >= 10.0 {
                stalls.append((startMs: (lastStepTS - startedAt) * 1000, durMs: span * 1000))
            }
        }
        lastStepTS = now
        lastActivity = activity
    }

    fileprivate func tick(_ dl: CADisplayLink) {
        if lastFrameTS > 0 {
            let gap = (dl.timestamp - lastFrameTS) * 1000
            frameGapsMs.append(gap)
            if Self.logPath != nil, gap >= 20.0 {
                note(String(format: "frameGap %.1fms", gap))
            }
        }
        lastFrameTS = dl.timestamp
    }

    private func finish(reason: String) {
        guard let kind = activeKind else { return }
        activeKind = nil
        finishTask?.cancel()
        finishTask = nil
        link?.invalidate()
        link = nil
        linkTarget = nil
        if let obs = observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), obs, .commonModes)
            observer = nil
        }

        let summary = Summary(
            sequence: sessionID,
            kind: kind,
            maxFrameMs: frameGapsMs.max() ?? 0,
            maxStallMs: maxStallSec * 1000,
            openToLandMs: landedAtMs ?? ((CACurrentMediaTime() - startedAt) * 1000),
            retargetCount: retargetCount,
            photoMovedCount: photoMovedCount,
            frameCount: frameGapsMs.count
        )
        lastSummary = summary
        if kind == "OPEN" {
            lastOpenSummary = summary
        }

        if let path = Self.logPath {
            let over20 = frameGapsMs.filter { $0 > 20.0 }.map { String(format: "%.1f", $0) }
            var out = "\n========================================\n"
            out += "SESSION #\(sessionID) [\(kind)] reason=\(reason) | \(summary.formatted) | >20ms=[\(over20.joined(separator: ","))]\n"
            if !stalls.isEmpty {
                out += "STALLS (>=10ms):\n"
                for s in stalls {
                    out += String(format: "  @+%6.1fms dur=%.1fms\n", s.startMs, s.durMs)
                }
            }
            out += "EVENTS:\n"
            for e in events {
                out += "  " + e + "\n"
            }
            if let data = out.data(using: .utf8) {
                let url = URL(fileURLWithPath: path)
                if FileManager.default.fileExists(atPath: path), let fh = try? FileHandle(forWritingTo: url) {
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                    try? fh.close()
                } else {
                    try? data.write(to: url)
                }
            }
        }
    }

    private final class Target: NSObject {
        weak var owner: ViewerOpenMetrics?
        init(owner: ViewerOpenMetrics) { self.owner = owner }
        @objc func tick(_ dl: CADisplayLink) {
            MainActor.assumeIsolated { owner?.tick(dl) }
        }
    }
}

/// UI-test-only accessibility probe exposing the latest `ViewerOpenMetrics`
/// summary under `debug.viewerOpenMetrics`.
struct ViewerOpenMetricsProbe: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityLabel(ViewerOpenMetrics.shared.lastOpenSummary?.formatted ?? ViewerOpenMetrics.shared.lastSummary.formatted)
                .accessibilityIdentifier("debug.viewerOpenMetrics")
        }
    }
}
#endif
