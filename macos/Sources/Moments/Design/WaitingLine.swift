import MomentsCore
import SwiftUI

/// Waiting inside a line of text (a settings row, a status row), where the
/// floating `WaitingIndicator` would be too tall. Same timing: nothing for
/// the first 0.4 seconds, then a small spinner and, when given, the words
/// saying what is awaited.
struct WaitingLine: View {
    var text: String? = nil
    @State private var isShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            if let text {
                Text(text)
                    .foregroundStyle(Paper.muted)
            }
        }
        .opacity(isShown ? 1 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text ?? String(localized: "Loading"))
        .accessibilityIdentifier("waiting")
        .task {
            try? await Task.sleep(for: .seconds(MotionTiming.waitIndicatorDelay))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) { isShown = true }
        }
    }
}
