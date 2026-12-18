import MomentsCore
import SwiftUI

/// Shared 48-bar warm-paper waveform rendered in a SwiftUI `Canvas`.
/// Draws immediately from `VoiceMemory.waveformBins` before audio downloads,
/// supports scrubbing, and provides 5-second VoiceOver stepping.
struct VoiceWaveformView: View {
    let amplitudes: [Double]
    let progress: Double
    let tint: Color
    var isLive: Bool = false
    var barHeight: CGFloat = 26
    var durationSeconds: Double = 0
    var onSeek: ((Double) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func barHeights(amplitudes: [Double], maxHeight: CGFloat, minHeight: CGFloat = 3) -> [CGFloat] {
        let count = WaveformBins.binCount
        let floor = min(maxHeight, max(1, minHeight))
        var resolved = [CGFloat](repeating: floor, count: count)
        guard !amplitudes.isEmpty, maxHeight > 0 else { return resolved }
        for i in 0..<count {
            let raw = amplitudes[min(amplitudes.count - 1, (i * amplitudes.count) / count)]
            let unit = raw.isFinite ? min(1, max(0, raw)) : 0
            resolved[i] = floor + CGFloat(unit) * (maxHeight - floor)
        }
        return resolved
    }

    static func progress(forLocationX x: CGFloat, width: CGFloat) -> Double {
        width > 0 && x.isFinite ? min(1, max(0, Double(x / width))) : 0
    }

    static func steppedProgress(current: Double, duration: Double, direction: Int, stepSeconds: Double = 5) -> Double {
        let base = current.isFinite ? min(1, max(0, current)) : 0
        let delta = duration.isFinite && duration > 0 ? (stepSeconds / duration) * Double(direction) : Double(direction) * 0.1
        return min(1, max(0, base + delta))
    }

    var body: some View {
        let clamped = progress.isFinite ? min(1, max(0, progress)) : 0
        let heights = Self.barHeights(amplitudes: amplitudes, maxHeight: barHeight)
        GeometryReader { proxy in
            Canvas { context, size in
                let count = heights.count
                guard count > 0, size.width > 0, size.height > 0 else { return }
                let gap: CGFloat = size.width < 120 ? 1.5 : 2
                let barW = max(1.5, min(3.5, (size.width - gap * CGFloat(count - 1)) / CGFloat(count)))
                let startX = max(0, (size.width - (barW * CGFloat(count) + gap * CGFloat(count - 1))) / 2)
                for i in 0..<count {
                    let h = min(size.height, heights[i])
                    let rect = CGRect(x: startX + CGFloat(i) * (barW + gap), y: (size.height - h) / 2, width: barW, height: h)
                    let played = !isLive && clamped > 0 && Double(i + 1) / Double(count) <= clamped + (0.5 / Double(count))
                    let color = isLive ? tint.opacity(0.9) : (played ? tint : tint.opacity(0.28))
                    context.fill(Path(roundedRect: rect, cornerRadius: barW / 2), with: .color(color))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { onSeek?(Self.progress(forLocationX: $0.location.x, width: proxy.size.width)) })
        }
        .frame(height: barHeight)
        .animation(isLive ? nil : Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: clamped)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Playback progress", table: "Voice"))
        .accessibilityValue(String(localized: "\(VoiceMemoryRules.formatDuration(durationSeconds * clamped)) of \(VoiceMemoryRules.formatDuration(durationSeconds))", table: "Voice"))
        .accessibilityAdjustableAction { direction in
            guard let onSeek else { return }
            let step = direction == .increment ? 1 : (direction == .decrement ? -1 : 0)
            if step != 0 { onSeek(Self.steppedProgress(current: clamped, duration: durationSeconds, direction: step)) }
        }
    }
}
