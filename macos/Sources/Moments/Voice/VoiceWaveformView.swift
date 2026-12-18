import MomentsCore
import SwiftUI

/// Shared warm-paper waveform rendered in a SwiftUI `Canvas`.
/// Adapts bar density to narrow widths (up to 48 bars), draws immediately from
/// `VoiceMemory.waveformBins` before audio downloads, supports scrubbing when
/// interactive, and softens live recording bars under Reduce Motion.
struct VoiceWaveformView: View {
    struct BarLayout: Equatable, Sendable {
        let count: Int
        let barWidth, gap, startX: CGFloat
        var contentWidth: CGFloat { count > 0 ? CGFloat(count) * barWidth + CGFloat(count - 1) * gap : 0 }
        var endX: CGFloat { startX + contentWidth }
    }

    enum AccessibilityMode: Equatable, Sendable { case hiddenLiveMeter, decorativePlayback, interactiveScrubber }

    let amplitudes: [Double]
    let progress: Double
    let tint: Color
    var isLive: Bool = false
    var barHeight: CGFloat = 26
    var durationSeconds: Double = 0
    var onSeek: ((Double) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func barLayout(forWidth width: CGFloat, maxBars: Int = WaveformBins.binCount) -> BarLayout {
        guard width.isFinite, width > 0, maxBars > 0 else { return BarLayout(count: 0, barWidth: 0, gap: 0, startX: 0) }
        let minBarW: CGFloat = 1.5, maxBarW: CGFloat = 3.5, gap: CGFloat = width < 120 ? 1.5 : 2
        let count = max(1, min(maxBars, Int(floor((width + gap) / (minBarW + gap)))))
        let available = width - gap * CGFloat(count - 1)
        let barW = count == 1 ? min(maxBarW, width) : min(maxBarW, max(0, available / CGFloat(count)))
        let totalSpan = barW * CGFloat(count) + gap * CGFloat(count - 1)
        return BarLayout(count: count, barWidth: barW, gap: gap, startX: max(0, (width - totalSpan) / 2))
    }

    static func barHeights(amplitudes: [Double], count: Int = WaveformBins.binCount, maxHeight: CGFloat, minHeight: CGFloat = 3) -> [CGFloat] {
        guard count > 0 else { return [] }
        let floor = min(maxHeight, max(1, minHeight))
        var resolved = [CGFloat](repeating: floor, count: count)
        guard !amplitudes.isEmpty, maxHeight > 0 else { return resolved }
        for i in 0..<count {
            let start = (i * amplitudes.count) / count, end = max(start + 1, ((i + 1) * amplitudes.count) / count)
            var peak = 0.0
            for idx in start..<min(amplitudes.count, end) where amplitudes[idx].isFinite {
                peak = max(peak, min(1, max(0, amplitudes[idx])))
            }
            resolved[i] = floor + CGFloat(peak) * (maxHeight - floor)
        }
        return resolved
    }

    static func renderedBarHeights(
        amplitudes: [Double], count: Int = WaveformBins.binCount, maxHeight: CGFloat,
        minHeight: CGFloat = 3, isLive: Bool = false, reduceMotion: Bool = false
    ) -> [CGFloat] {
        guard count > 0 else { return [] }
        let floor = min(maxHeight, max(1, minHeight))
        guard isLive && reduceMotion else { return barHeights(amplitudes: amplitudes, count: count, maxHeight: maxHeight, minHeight: minHeight) }
        guard !amplitudes.isEmpty, maxHeight > 0 else { return [CGFloat](repeating: floor, count: count) }
        let finiteSum = amplitudes.reduce(0.0) { $0 + ($1.isFinite ? min(1, max(0, $1)) : 0) }
        let steadyUnit = finiteSum / Double(max(amplitudes.count, WaveformBins.binCount))
        return [CGFloat](repeating: floor + CGFloat(steadyUnit) * (maxHeight - floor), count: count)
    }

    static func accessibilityMode(isLive: Bool, hasSeekHandler: Bool) -> AccessibilityMode {
        isLive ? .hiddenLiveMeter : (hasSeekHandler ? .interactiveScrubber : .decorativePlayback)
    }

    static func progress(forLocationX x: CGFloat, width: CGFloat) -> Double {
        let layout = barLayout(forWidth: width)
        guard layout.contentWidth > 0, x.isFinite else { return 0 }
        return min(1, max(0, Double((x - layout.startX) / layout.contentWidth)))
    }

    static func steppedProgress(current: Double, duration: Double, direction: Int, stepSeconds: Double = 5) -> Double {
        let base = current.isFinite ? min(1, max(0, current)) : 0
        let delta = duration.isFinite && duration > 0 ? (stepSeconds / duration) * Double(direction) : Double(direction) * 0.1
        return min(1, max(0, base + delta))
    }

    var body: some View {
        let clamped = progress.isFinite ? min(1, max(0, progress)) : 0
        let mode = Self.accessibilityMode(isLive: isLive, hasSeekHandler: onSeek != nil)
        let surface = GeometryReader { proxy in
            let canvas = waveformCanvas(clamped: clamped)
            if mode == .interactiveScrubber, let onSeek {
                canvas.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged {
                    onSeek(Self.progress(forLocationX: $0.location.x, width: proxy.size.width))
                })
            } else {
                canvas
            }
        }
        .frame(height: barHeight)
        .animation(isLive ? nil : Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: clamped)

        if mode == .interactiveScrubber {
            surface
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(localized: "Playback progress", table: "Voice"))
                .accessibilityValue(String(localized: "\(VoiceMemoryRules.formatDuration(durationSeconds * clamped)) of \(VoiceMemoryRules.formatDuration(durationSeconds))", table: "Voice"))
                .accessibilityAdjustableAction { direction in
                    guard let onSeek else { return }
                    let step = direction == .increment ? 1 : (direction == .decrement ? -1 : 0)
                    if step != 0 { onSeek(Self.steppedProgress(current: clamped, duration: durationSeconds, direction: step)) }
                }
        } else {
            surface.accessibilityHidden(true)
        }
    }

    private func waveformCanvas(clamped: Double) -> some View {
        Canvas { context, size in
            let layout = Self.barLayout(forWidth: size.width)
            guard layout.count > 0, size.height > 0 else { return }
            let heights = Self.renderedBarHeights(
                amplitudes: amplitudes, count: layout.count, maxHeight: min(barHeight, size.height),
                isLive: isLive, reduceMotion: reduceMotion
            )
            for i in 0..<layout.count {
                let h = min(size.height, heights[i])
                let rect = CGRect(x: layout.startX + CGFloat(i) * (layout.barWidth + layout.gap), y: (size.height - h) / 2, width: layout.barWidth, height: h)
                let played = !isLive && clamped > 0 && Double(i + 1) / Double(layout.count) <= clamped + (0.5 / Double(layout.count))
                let color = isLive ? tint.opacity(reduceMotion ? 0.65 : 0.9) : (played ? tint : tint.opacity(0.28))
                context.fill(Path(roundedRect: rect, cornerRadius: layout.barWidth / 2), with: .color(color))
            }
        }
    }
}
