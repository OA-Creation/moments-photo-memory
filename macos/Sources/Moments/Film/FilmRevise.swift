import AVFoundation
import MomentsCore
import SwiftData
import SwiftUI

/// The seven styles as tiles, then the styles kept from earlier samples,
/// one picked; where a film starts, also "In your own words". Used where a
/// film starts and where it is drawn again in another style.
struct FilmStyleGrid: View {
    @Binding var styleID: String
    /// Shown on the tile of the style the film has now.
    var current: String?
    /// Ends with the "In your own words" tile.
    var offersOwn = false
    private let director = FilmDirector.shared

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4), alignment: .leading, spacing: 14) {
            ForEach(FilmStyle.all) { style in
                tile(id: style.id, name: style.name, line: style.line) {
                    Image(style.imageName)
                        .resizable()
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                }
            }
            ForEach(director.folder.customStyles()) { style in
                tile(id: style.id, name: style.name, line: style.asked) {
                    kept(style)
                }
            }
            if offersOwn {
                tile(id: FilmCustomStyle.relayID, name: String(localized: "In Your Own Words"), line: String(localized: "Say what you'd like it to look like")) {
                    ZStack {
                        Paper.well
                        VStack(spacing: 6) {
                            Image(systemName: "pencil.line")
                                .font(.title2)
                                .foregroundStyle(Paper.accent)
                            Text(String(localized: "Write a few words, your own style"))
                                .font(.caption)
                                .foregroundStyle(Paper.muted)
                        }
                    }
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                }
            }
        }
    }

    @ViewBuilder
    private func kept(_ style: FilmCustomStyle) -> some View {
        if let url = director.folder.customStylePoster(style.id), let image = ImageDecoding.image(at: url) {
            Color.clear
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay(Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill))
                .clipped()
        } else {
            Paper.well.aspectRatio(16.0 / 9.0, contentMode: .fit)
        }
    }

    private func tile<Picture: View>(id: String, name: String, line: String, @ViewBuilder picture: () -> Picture) -> some View {
        let selected: Bool = id == styleID
        let shown: String = id == current ? String(localized: "This film now") : line
        return FilmStyleTileButton(id: id, name: name, line: shown, selected: selected, picture: picture()) {
            styleID = id
        }
    }
}

private struct FilmStyleTileButton<Picture: View>: View {
    let id: String
    let name: String
    let line: String
    let selected: Bool
    let picture: Picture
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                picture
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                Text(name)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                Text(line)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
            }
            .paperCard(cornerRadius: PaperRadius.group, padding: 6, selected: selected)
            .overlay(
                RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous)
                    .strokeBorder(!selected && isHovered ? Paper.ink.opacity(0.14) : .clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isHovered)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("film.style.\(id)")
    }
}

/// Pre-highlighted initial style and model selection for `FilmRestyleSheet`
/// and `FilmReviseSheet`, derived from the version currently shown.
struct FilmRestyleSelection: Equatable, Sendable {
    var styleID: String
    var modelID: String

    static func initial(
        currentVersion: FilmChapterRecord.Version?,
        record: FilmChapterRecord?,
        effectiveModelID: String?
    ) -> FilmRestyleSelection {
        let style = currentVersion?.style ?? record?.style ?? FilmStyle.defaultID
        let model = currentVersion?.model ?? record?.model ?? effectiveModelID ?? ""
        return FilmRestyleSelection(styleID: style, modelID: model)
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
    @State private var modelID = ""
    private let director = FilmDirector.shared

    var body: some View {
        let film = director.latestFilm(trip.id)
        let shots: [FilmScript.Shot] = director.folder.script(trip.id, version: film?.version.id)?.shots ?? []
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
                        Text(String(localized: "Optional, AI finds them itself"))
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
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("film.revise.shots")
                }
                FilmModelRow(modelID: $modelID, accessibilityID: "film.revise.model")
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
                let chosenModel: String? = modelID.isEmpty ? nil : modelID
                Task { await director.revise(trip, wish: sentence, shots: shots, model: chosenModel, container: container) }
                onStarted()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("film.revise.go")
        }
        .frame(width: 820)
        .onAppear {
            let initial = FilmRestyleSelection.initial(
                currentVersion: film?.version,
                record: director.records[trip.id],
                effectiveModelID: director.studio.effectiveModelID
            )
            if modelID.isEmpty { modelID = initial.modelID }
        }
        .task(id: film?.version.id) {
            guard let film, let script = director.folder.script(trip.id, version: film.version.id) else { return }
            stills = await FilmShotStills.load(film.film, script: script)
        }
    }

    private func subtitle(_ version: FilmChapterRecord.Version?) -> String {
        guard let version else { return title }
        var parts: [String] = []
        if let number = version.number {
            parts.append(String(format: String(localized: "%@ · Version %lld"), title, number))
        } else {
            parts.append(title)
        }
        parts.append(FilmStyle.name(version.style))
        if let model = version.modelLabel, !model.isEmpty {
            parts.append(model)
        }
        return parts.joined(separator: " · ")
    }

    private var estimate: String {
        picked.isEmpty
            ? String(localized: "AI finds what to redraw, about 5 to 20 minutes")
            : String(format: String(localized: "Only the %lld shots picked are redrawn, about 5 to 15 minutes"), picked.count)
    }

    private func still(_ shot: FilmScript.Shot, number: Int) -> some View {
        let selected: Bool = picked.contains(shot.id)
        return FilmShotStillButton(
            shotID: shot.id,
            draw: shot.draw,
            number: number,
            image: stills[shot.id],
            selected: selected
        ) {
            if selected { picked.remove(shot.id) } else { picked.insert(shot.id) }
        }
    }
}

private struct FilmShotStillButton: View {
    let shotID: String
    let draw: String
    let number: Int
    let image: CGImage?
    let selected: Bool
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                Paper.well
                if let image {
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
            .overlay(
                RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous)
                    .strokeBorder(!selected && isHovered ? Paper.ink.opacity(0.16) : .clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isHovered)
        .help(draw)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: String(localized: "Shot %lld"), number))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("film.revise.shot.\(shotID)")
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

/// "Change style": the same script, drawn again in another style or with
/// another model. The film before stays.
struct FilmRestyleSheet: View {
    let trip: TimelineTrip
    let title: String
    var onBack: () -> Void
    var onStarted: () -> Void
    @Environment(\.modelContext) private var modelContext
    @State private var styleID = ""
    @State private var modelID = ""
    private let director = FilmDirector.shared

    var body: some View {
        let currentVersion = director.latestFilm(trip.id)?.version
        let current: String = currentVersion?.style ?? director.records[trip.id]?.style ?? FilmStyle.defaultID
        let currentModel: String? = currentVersion?.model ?? director.records[trip.id]?.model
        let styleChanged: Bool = !styleID.isEmpty && styleID != current
        let modelChanged: Bool = director.studio.hasMultipleModels && !modelID.isEmpty && modelID != currentModel
        let subtitleText: String = director.studio.hasMultipleModels
            ? String(format: String(localized: "%@ · The same script, drawn again in another style or model"), title)
            : String(format: String(localized: "%@ · The same script, drawn again in another style"), title)
        PaperSheet(String(localized: "Change Style"), subtitle: subtitleText) {
            VStack(alignment: .leading, spacing: 12) {
                FilmStyleGrid(styleID: $styleID, current: current)
                FilmModelRow(modelID: $modelID, accessibilityID: "film.restyle.model")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Uses your relay's AI allowance · about 10 to 40 minutes"))
                Text(String(localized: "The film before stays, so you can change back"))
            }
            .font(.callout)
            .foregroundStyle(Paper.muted)
            Spacer(minLength: 12)
            Button(String(localized: "Cancel"), action: onBack)
                .keyboardShortcut(.cancelAction)
            Button(!styleChanged && modelChanged ? String(localized: "Draw with This Model") : String(localized: "Draw in This Style")) {
                let container = modelContext.container
                let style = styleID.isEmpty ? current : styleID
                let chosenModel: String? = modelID.isEmpty ? nil : modelID
                Task { await director.restyle(trip, style: style, model: chosenModel, container: container) }
                onStarted()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!(styleChanged || modelChanged))
            .accessibilityIdentifier("film.restyle.go")
        }
        .frame(width: 820)
        .onAppear {
            let initial = FilmRestyleSelection.initial(
                currentVersion: currentVersion,
                record: director.records[trip.id],
                effectiveModelID: director.studio.effectiveModelID
            )
            if styleID.isEmpty { styleID = initial.styleID }
            if modelID.isEmpty { modelID = initial.modelID }
        }
    }
}
