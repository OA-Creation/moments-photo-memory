import AVFoundation
import MomentsCore
import SwiftData
import SwiftUI

/// "The sample is ready": the three seconds Claude drew in the style the
/// people described, looping, beside their words and how Claude understood
/// them. "That's It, Make the Whole Film" keeps the style as a card any
/// later chapter can pick and writes the script in it; "Change the Words"
/// goes back to the words, and the next sample starts from this one.
struct FilmSampleSheet: View {
    let trip: TimelineTrip
    let title: String
    var onChangeWords: () -> Void
    var onClose: () -> Void
    @Environment(\.modelContext) private var modelContext
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?
    private let director = FilmDirector.shared

    init(
        trip: TimelineTrip,
        title: String,
        initialPlayer: AVQueuePlayer? = nil,
        onChangeWords: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.trip = trip
        self.title = title
        self._player = State(initialValue: initialPlayer)
        self.onChangeWords = onChangeWords
        self.onClose = onClose
    }

    var body: some View {
        let style: FilmCustomStyle? = director.folder.sample(trip.id)
        PaperSheet(String(localized: "The Sample Is Ready"),
                   subtitle: String(format: String(localized: "%@ · A style in your own words"), title)) {
            HStack(alignment: .top, spacing: 24) {
                ZStack {
                    Paper.well
                    if let player {
                        FilmBorderlessVideoView(player: player)
                    }
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(width: 500)
                .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("film.sample.video")
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "What you wrote")).font(.headline)
                    Text(style?.asked ?? director.records[trip.id]?.sampleWords ?? "")
                        .foregroundStyle(Paper.muted)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Paper.rule).frame(width: 2)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    if let style, !style.lines.isEmpty {
                        let modelLabel: String? = director.records[trip.id]?.modelLabel
                        let heading: String = if let modelLabel, !modelLabel.isEmpty {
                            String(format: String(localized: "How %@ understood it"), modelLabel)
                        } else {
                            String(localized: "How AI understood it")
                        }
                        Text(heading).font(.headline)
                            .padding(.top, 6)
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                            ForEach(Array(style.lines.enumerated()), id: \.offset) { _, line in
                                GridRow {
                                    Text(line.label)
                                        .foregroundStyle(Paper.accent)
                                    Text(line.text)
                                        .foregroundStyle(Paper.ink)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .accessibilityIdentifier("film.sample.understood")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            Text(String(localized: "This style is kept as a card, so later chapters can pick it too"))
                .font(.callout)
                .foregroundStyle(Paper.muted)
            Spacer(minLength: 12)
            Button(String(localized: "Change the Words"), action: onChangeWords)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("film.sample.words")
            Button(String(localized: "That's It, Make the Whole Film")) {
                let container = modelContext.container
                Task { await director.takeSample(trip, container: container) }
                onClose()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(style == nil)
            .accessibilityIdentifier("film.sample.take")
        }
        .frame(width: 900)
        .onAppear(perform: play)
        .onDisappear { player?.pause() }
    }

    /// Loops the three seconds, muted, as the tiles on the mock-up do.
    private func play() {
        let url = director.folder.sampleFolder(trip.id).appendingPathComponent("sample.mp4")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let queue = AVQueuePlayer()
        queue.isMuted = true
        looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
        player = queue
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return }
        #endif
        queue.play()
    }
}
