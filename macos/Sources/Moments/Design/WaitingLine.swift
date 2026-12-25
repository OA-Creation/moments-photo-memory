import MomentsCore
import SwiftUI

/// Waiting inside a line of text (a settings row, a status row), where the
/// floating `WaitingIndicator` would be too tall. Same timing: nothing for
/// the first 0.4 seconds, then a small spinner and, when given, the words
/// saying what is awaited. The line takes its room from the start; where
/// that would push other things aside, add it only once `waitDue` says so,
/// with no `delay` of its own.
struct WaitingLine: View {
    var text: String? = nil
    var delay: Double = MotionTiming.waitIndicatorDelay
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
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) { isShown = true }
        }
    }
}

extension View {
    /// Sets `isDue` once `isWaiting` has lasted as long as a wait may stay
    /// unseen, so a short wait never moves the things beside its line.
    func waitDue(_ isWaiting: Bool, isDue: Binding<Bool>) -> some View {
        task(id: isWaiting) {
            isDue.wrappedValue = false
            guard isWaiting else { return }
            try? await Task.sleep(for: .seconds(MotionTiming.waitIndicatorDelay))
            guard !Task.isCancelled else { return }
            isDue.wrappedValue = true
        }
    }
}
