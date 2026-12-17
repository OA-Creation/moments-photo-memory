#if DEBUG
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// UI-test-only, enabled by `-MomentsUITestFlashDir <folder>`: after every
/// click or key press it captures Moments' own windows about 60 times a
/// second for 1.5 s and writes a per-frame report plus the frames of any
/// flash (a frame that differs from both the frame before the click and the
/// settled frame) into the folder. Own windows need no screen-recording
/// permission, so this also works on the CI Mac.
@MainActor
enum FlashProbe {
    private struct Frame {
        let time: TimeInterval
        let image: CGImage
        let luma: [Float]
    }

    private static var folder: URL?
    private static var monitor: Any?
    private static var timer: Timer?
    private static var deadline: TimeInterval = 0
    private static var session: (label: String, start: TimeInterval, before: [Int: Frame], frames: [Int: [Frame]],
                                 controlsBefore: [String: CGRect], controls: [String: [CGRect]])?
    private static var sessionCount = 0
    /// `-MomentsUITestFlashKeepFrames`: every changed frame is written too,
    /// to look at a motion frame by frame.
    private static let keepsFrames = ProcessInfo.processInfo.arguments.contains("-MomentsUITestFlashKeepFrames")
    private static var report = ""
    private static let clock = CACurrentMediaTime()
    private static var lastEventTimestamp: TimeInterval?

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    /// CGWindowListCreateImage is unavailable to Swift on the current SDK but
    /// still present; it captures this app's own windows without permission.
    private static let createImage: CreateImage? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CreateImage.self)
    }()

    static func startIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-MomentsUITestFlashDir"), index + 1 < arguments.count else { return }
        let url = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folder = url
        append("capture available: \(createImage != nil)")
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { event in
            MainActor.assumeIsolated {
                noteEventIfNeeded(event)
            }
            return event
        }
    }

    /// Lets a view's local event monitor (which AppKit may invoke before
    /// `FlashProbe`'s monitor and consume by returning `nil`) hand the event
    /// to `FlashProbe` first so the capture session is never dropped.
    static func noteEventIfNeeded(_ event: NSEvent) {
        guard folder != nil else { return }
        guard event.type == .leftMouseDown || event.type == .keyDown else { return }
        if lastEventTimestamp == event.timestamp { return }
        lastEventTimestamp = event.timestamp
        let label = event.type == .keyDown ? "key \(event.charactersIgnoringModifiers ?? "")" : "click in \(event.window?.title ?? "-")"
        begin(label)
    }

    private static func now() -> TimeInterval { CACurrentMediaTime() - clock }

    private static func begin(_ label: String) {
        finishSession()
        // The event has not been handled yet, so this is the frame before the click.
        var before: [Int: Frame] = [:]
        for window in captureWindows() { before[window.key] = window.value }
        session = (label, now(), before, [:], controlFrames(), [:])
        deadline = now() + 1.5
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { _ in
            MainActor.assumeIsolated { tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private static func tick() {
        guard session != nil else { return }
        for (number, frame) in captureWindows() {
            // Keep only frames that changed, so a session holds a few images, not 90.
            if let last = session?.frames[number]?.last, changedShare(frame.luma, last.luma) == 0 { continue }
            session?.frames[number, default: []].append(frame)
            if keepsFrames, let start = session?.start {
                write(frame.image, name: String(format: "frame-%02d-w%d-%04d", sessionCount + 1, number, Int((frame.time - start) * 1000)))
            }
        }
        for (key, rect) in controlFrames() where session?.controls[key]?.last != rect {
            session?.controls[key, default: []].append(rect)
        }
        if now() > deadline {
            finishSession()
            timer?.invalidate()
            timer = nil
        }
    }

    /// Segmented controls and split-view columns, in window coordinates: an
    /// AppKit control drawn wider than SwiftUI's slot shows up here even when
    /// it covers too few pixels for the image check.
    private static func controlFrames() -> [String: CGRect] {
        var result: [String: CGRect] = [:]
        for window in NSApp.windows where window.isVisible && window.windowNumber > 0 {
            guard let content = window.contentView else { continue }
            var segmented = 0
            var splits = 0
            func visit(_ view: NSView) {
                // Keyed by accessibility identifier where there is one, so a
                // cell's control appearing or scrolling away cannot shift keys.
                if view is NSSegmentedControl, !view.isHiddenOrHasHiddenAncestor {
                    let identifier = view.accessibilityIdentifier()
                    let name = identifier.isEmpty ? "segmented\(segmented)" : identifier
                    result["w\(window.windowNumber) \(name)"] = view.convert(view.bounds, to: nil)
                    if identifier.isEmpty { segmented += 1 }
                }
                if let split = view as? NSSplitView {
                    for (index, column) in split.arrangedSubviews.enumerated() {
                        result["w\(window.windowNumber) split\(splits) column\(index)"] = column.convert(column.bounds, to: nil)
                    }
                    splits += 1
                }
                view.subviews.forEach(visit)
            }
            visit(content)
        }
        return result
    }

    private static func captureWindows() -> [Int: Frame] {
        guard let createImage else { return [:] }
        var result: [Int: Frame] = [:]
        let time = now()
        for window in NSApp.windows where window.isVisible && window.windowNumber > 0 {
            // .optionIncludingWindow = 1 << 3, .boundsIgnoreFraming = 1 << 0, .nominalResolution = 1 << 4
            guard let image = createImage(.null, 1 << 3, UInt32(window.windowNumber), (1 << 0) | (1 << 4))?.takeRetainedValue(),
                  image.width > 8, image.height > 8 else { continue }
            result[window.windowNumber] = Frame(time: time, image: image, luma: lumaGrid(image))
        }
        return result
    }

    /// A 48x30 luma grid is enough to see a window-wide flash.
    private static func lumaGrid(_ image: CGImage) -> [Float] {
        let w = 48, h = 30
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.interpolationQuality = .medium
            context?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (0..<(w * h)).map { i in
            (0.2126 * Float(pixels[i * 4]) + 0.7152 * Float(pixels[i * 4 + 1]) + 0.0722 * Float(pixels[i * 4 + 2])) / 255
        }
    }

    private static func changedShare(_ a: [Float], _ b: [Float], threshold: Float = 0.08) -> Float {
        guard a.count == b.count else { return 1 }
        var changed = 0
        for i in a.indices where abs(a[i] - b[i]) > threshold { changed += 1 }
        return Float(changed) / Float(a.count)
    }

    /// Share of cells whose luminance steps outside the closed `[before, settled]`
    /// range by more than `threshold`. Smooth monotonic cross-fades and split-region
    /// transitions stay inside the interval (0), while real flashes — blank paper,
    /// grey placeholders, empty viewer cards, or dark glitches — step outside it.
    static func transientShare(
        frame: [Float],
        before: [Float]?,
        settled: [Float],
        threshold: Float = 0.08
    ) -> Float {
        guard let before else { return changedShare(frame, settled, threshold: threshold) }
        guard frame.count == before.count, frame.count == settled.count, !frame.isEmpty else { return 1 }
        var transient = 0
        for i in frame.indices {
            let low = min(before[i], settled[i]) - threshold
            let high = max(before[i], settled[i]) + threshold
            if frame[i] < low || frame[i] > high {
                transient += 1
            }
        }
        return Float(transient) / Float(frame.count)
    }

    private static func finishSession() {
        guard let current = session else { return }
        session = nil
        sessionCount += 1
        var text = String(format: "#%d %@ at %.2fs\n", sessionCount, current.label, current.start)
        for (number, frames) in current.frames.sorted(by: { $0.key < $1.key }) {
            guard let settled = frames.last else { continue }
            let before = current.before[number]
            var worst: Frame?
            var worstScore: Float = 0
            var lines: [String] = []
            for frame in frames {
                let vsBefore = before.map { changedShare(frame.luma, $0.luma) } ?? 1
                let vsEnd = changedShare(frame.luma, settled.luma)
                let mean = frame.luma.reduce(0, +) / Float(max(frame.luma.count, 1))
                lines.append(String(format: "%4.0fms %dx%d mean %.3f vsBefore %.2f vsEnd %.2f",
                                    (frame.time - current.start) * 1000, frame.image.width, frame.image.height, mean, vsBefore, vsEnd))
                let score = transientShare(frame: frame.luma, before: before?.luma, settled: settled.luma)
                if score > worstScore { worstScore = score; worst = frame }
            }
            let flash = worstScore > 0.2
            text += String(format: "  window %d: %d changed frames, worst transient %.2f%@\n", number, frames.count, worstScore, flash ? " FLASH" : "")
            // Only frames whose content changed, to keep the log readable.
            var previous: String?
            for line in lines {
                let key = String(line.dropFirst(7))
                if key != previous { text += "    \(line)\n" }
                previous = key
            }
            if worstScore > 0.02, let worst {
                if let before { write(before.image, name: "\(sessionCount)-w\(number)-1-before") }
                write(worst.image, name: "\(sessionCount)-w\(number)-2-flash")
                write(settled.image, name: "\(sessionCount)-w\(number)-3-after")
            }
        }
        for (key, rects) in current.controls.sorted(by: { $0.key < $1.key }) {
            guard let settled = rects.last else { continue }
            let before = current.controlsBefore[key]
            let describe = { (r: CGRect) in String(format: "(%.1f,%.1f %.1fx%.1f)", r.minX, r.minY, r.width, r.height) }
            // A frame that is neither where it started nor where it settled.
            let transient = rects.contains { $0 != settled && $0 != before }
            text += "  \(key): \(before.map(describe) ?? "-") -> \(rects.map(describe).joined(separator: " -> "))\(transient ? " CONTROL-JUMP" : "")\n"
        }
        append(text)
    }

    private static func write(_ image: CGImage, name: String) {
        guard let folder,
              let destination = CGImageDestinationCreateWithURL(folder.appending(path: "\(name).png") as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }

    private static func append(_ text: String) {
        report += text + "\n"
        guard let folder else { return }
        try? report.write(to: folder.appending(path: "report.txt"), atomically: true, encoding: .utf8)
    }
}
#endif
