import AVFoundation
import MomentsCore
import SwiftData
import SwiftUI

/// The seven styles as tiles, one picked; used where a film starts and
/// where it is drawn again in another style.
struct FilmStyleGrid: View {
    @Binding var styleID: String
    /// Shown on the tile of the style the film has now.
    var current: String?

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4), alignment: .leading, spacing: 14) {
            ForEach(FilmStyle.all) { style in
                tile(style)
            }
        }
    }

    private func tile(_ style: FilmStyle) -> some View {
        let selected: Bool = style.id == styleID
        let line: String = style.id == current ? String(localized: "This film now") : style.line
        return Button {
            styleID = style.id
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Image(style.imageName)
                    .resizable()
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                Text(style.name)
                    .foregroundStyle(Paper.ink)
                Text(line)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
            }
            .paperCard(cornerRadius: PaperRadius.group, padding: 6, selected: selected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("film.style.\(style.id)")
    }
}

// MARK: - Change it

/// "Change it": one sentence about what to change and, if they like, the
/// shots it is about (otherwise Claude finds them). Only those shots are
/// drawn again, from the film's own sources; the film before stays and
/// can be played again. On the partner's Mac it waits for the owner's yes
/// like any other run.
struct FilmReviseSheet: View {
    let trip: TimelineTrip
    let title: String
    var onBack: () -> Void
    var onStarted: () -> Void
    @Environment(\.modelContext) private var modelContext
    @State private var wish = ""
    @State private var picked: Set<String> = []
    @State private var stills: [String: CGImage] = [:]
    private let director = FilmDirector.shared

    var body: some View {
        let film = director.latestFilm(trip.id)
        let shots: [FilmScript.Shot] = director.folder.script(trip.id)?.shots ?? []
        PaperSheet(String(localized: "Change It"), subtitle: subtitle(film?.version)) {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "What to change")).font(.headline)
                TextField(String(localized: "For example: make the cat a little rounder, and the bun in its mouth bigger"),
                          text: $wish, axis: .vertical)
                    .lineLimit(3...5)
                    .textFieldStyle(.paper)
                    .accessibilityIdentifier("film.revise.wish")
                if !shots.isEmpty {
                    HStack {
                        Text(String(localized: "Which shots")).font(.headline)
                        Spacer()
                        Text(String(localized: "Optional, Claude finds them itself"))
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                    }
                    .padding(.top, 6)
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 10) {
                            ForEach(Array(shots.enumerated()), id: \.element.id) { index, shot in
                                still(shot, number: index + 1)
                            }
                        }
                        .padding(4)
                    }
                    .frame(height: 104)
                    .accessibilityIdentifier("film.revise.shots")
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 2) {
                Text(estimate)
                Text(String(localized: "The film before stays, so you can change back"))
            }
            .font(.callout)
            .foregroundStyle(Paper.muted)
            Spacer(minLength: 12)
            Button(String(localized: "Cancel"), action: onBack)
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "Start Changing")) {
                let container = modelContext.container
                let sentence = wish
                let shots = picked
                Task { await director.revise(trip, wish: sentence, shots: shots, container: container) }
                onStarted()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("film.revise.go")
        }
        .frame(width: 820)
        .task(id: film?.version.id) {
            guard let film, let script = director.folder.script(trip.id) else { return }
            stills = await FilmShotStills.load(film.film, script: script)
        }
    }

    private func subtitle(_ version: FilmChapterRecord.Version?) -> String {
        guard let number = version?.number else { return title }
        return String(format: String(localized: "%@ · Version %lld"), title, number)
    }

    private var estimate: String {
        picked.isEmpty
            ? String(localized: "Claude finds what to redraw, about 5 to 20 minutes")
            : String(format: String(localized: "Only the %lld shots picked are redrawn, about 5 to 15 minutes"), picked.count)
    }

    private func still(_ shot: FilmScript.Shot, number: Int) -> some View {
        let selected: Bool = picked.contains(shot.id)
        return Button {
            if selected { picked.remove(shot.id) } else { picked.insert(shot.id) }
        } label: {
            ZStack {
                Paper.well
                if let image = stills[shot.id] {
                    Image(decorative: image, scale: 2)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Text(verbatim: "\(number)")
                        .font(.headline)
                        .foregroundStyle(Paper.muted)
                }
            }
            .frame(width: 160, height: 90)
            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
            .paperCard(cornerRadius: PaperRadius.group, padding: 2, selected: selected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(shot.draw)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: String(localized: "Shot %lld"), number))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("film.revise.shot.\(shot.id)")
    }
}

/// One still for each shot, a moment after its cut, taken from the film
/// itself off the main thread. A film that can't be read gives none, and
/// the shots show their numbers instead.
enum FilmShotStills {
    static func load(_ film: URL, script: FilmScript) async -> [String: CGImage] {
        let moments = FilmRevision.moments(script)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: film))
        generator.maximumSize = CGSize(width: 320, height: 180)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
        var stills: [String: CGImage] = [:]
        for moment in moments {
            if Task.isCancelled { break }
            guard let frame = try? await generator.image(at: CMTime(seconds: moment.still, preferredTimescale: 600)).image else { continue }
            stills[moment.id] = frame
        }
        return stills
    }
}

// MARK: - Change style

/// "Change style": the same script, drawn again in another style. The film
/// before stays.
struct FilmRestyleSheet: View {
    let trip: TimelineTrip
    let title: String
    var onBack: () -> Void
    var onStarted: () -> Void
    @Environment(\.modelContext) private var modelContext
    @State private var styleID = ""
    private let director = FilmDirector.shared

    var body: some View {
        let current: String = director.latestFilm(trip.id)?.version.style ?? director.records[trip.id]?.style ?? FilmStyle.defaultID
        PaperSheet(String(localized: "Change Style"),
                   subtitle: String(format: String(localized: "%@ · The same script, drawn again in another style"), title)) {
            FilmStyleGrid(styleID: $styleID, current: current)
        } footer: {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Uses your Claude allowance · about 10 to 40 minutes"))
                Text(String(localized: "The film before stays, so you can change back"))
            }
            .font(.callout)
            .foregroundStyle(Paper.muted)
            Spacer(minLength: 12)
            Button(String(localized: "Cancel"), action: onBack)
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "Draw in This Style")) {
                let container = modelContext.container
                let style = styleID
                Task { await director.restyle(trip, style: style, container: container) }
                onStarted()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(styleID.isEmpty || styleID == current)
            .accessibilityIdentifier("film.restyle.go")
        }
        .frame(width: 820)
    }
}
