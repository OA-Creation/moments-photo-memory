import AppKit
import MomentsCore
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The film panels (and inline unlinked setup popover) a chapter page opens,
/// all on one modifier so the page itself only holds which one is open.
struct FilmPanels: ViewModifier {
    let trip: TimelineTrip
    let title: String
    let itemByID: [String: MediaItem]
    @Binding var panel: FilmPanel?
    let setupPopover: ClampedPopoverState
    @Environment(\.openSettings) private var openSettings
    @Environment(\.locale) private var locale
    @Environment(ClampedPopoverState.self) private var filterPopover: ClampedPopoverState?
    @State private var setupSession = FilmSetupSession()
    @State private var importingInvite = false
    private let director = FilmDirector.shared

    func body(content: Content) -> some View {
        content
            .overlay {
                ClampedPopoverOverlay(state: setupPopover) {
                    FilmSetupPopoverContent(
                        session: setupSession,
                        onConnectText: {
                            Task {
                                if await setupSession.connectPastedInvite() {
                                    finishConnection()
                                }
                            }
                        },
                        onImportFile: {
                            setupSession.clearProblem()
                            importingInvite = true
                        },
                        onOpenSettings: {
                            setupPopover.dismiss()
                            SettingsJump.request(SettingsJump.film)
                            openSettings()
                        }
                    )
                    .tint(Paper.accent)
                    .environment(\.locale, locale)
                }
            }
            .fileImporter(isPresented: $importingInvite, allowedContentTypes: [.json]) { result in
                guard case .success(let url) = result else { return }
                Task {
                    if await setupSession.connectInviteFile(url) {
                        finishConnection()
                    }
                }
            }
            .onChange(of: trip.id) { _, _ in
                setupPopover.dismiss()
            }
            .onChange(of: filterPopover?.isPresented) { _, presented in
                if presented == true { setupPopover.dismiss() }
            }
            .onChange(of: director.studio.link != nil) { _, linked in
                if linked {
                    setupPopover.dismiss()
                    director.follow()
                }
            }
            .onChange(of: setupPopover.isPresented) { _, presented in
                if !presented { setupSession.clearProblem() }
            }
            .sheet(item: $panel) { which in
                switch which {
                case .cast:
                    FilmCastSheet(trip: trip, title: title) { panel = nil }
                case .characters:
                    FilmCharacterSheet(trip: trip, title: title) { panel = nil }
                case .start:
                    FilmStartSheet(trip: trip, title: title) { panel = nil }
                case .script:
                    FilmScriptSheet(trip: trip, title: title, itemByID: itemByID) { panel = nil }
                case .player:
                    FilmPlayerSheet(chapterID: trip.id, title: title, open: { panel = $0 }) { panel = nil }
                case .revise:
                    FilmReviseSheet(trip: trip, title: title, onBack: { panel = .player }) { panel = nil }
                case .restyle:
                    FilmRestyleSheet(trip: trip, title: title, onBack: { panel = .player }) { panel = nil }
                case .sample:
                    FilmSampleSheet(trip: trip, title: title, onChangeWords: { panel = .start }) { panel = nil }
                }
            }
    }

    private func finishConnection() {
        setupPopover.dismiss()
        director.follow()
        panel = FilmToolbarButton.nextPanel(stage: director.stage(for: trip.id), director: director)
    }
}

// MARK: - Characters, the first time

/// "Draw the characters first": the two people (and, if they like, up to
/// two others often in this chapter), each with an optional line.
struct FilmCastSheet: View {
    static let castLimit = 4

    let trip: TimelineTrip
    let title: String
    var onClose: () -> Void
    @Environment(\.modelContext) private var modelContext
    @State private var wishes: [String: String] = [:]
    @State private var friends: [String] = []
    @State private var candidates: [String] = []
    private let director = FilmDirector.shared

    private var cast: [(key: String, name: String, role: String?)] {
        let me: String = FilmPackage.Role.me.rawValue
        let partner: String = FilmPackage.Role.partner.rawValue
        return [
            (key: me, name: AuthorNames.label(isOwn: true), role: nil),
            (key: partner, name: AuthorNames.label(isOwn: false), role: String(localized: "Partner")),
        ] + friends.map { (key: $0, name: $0, role: nil) }
    }

    var body: some View {
        PaperSheet(String(localized: "Draw the Characters First"),
                   subtitle: String(localized: "AI looks at the photos you are in and draws you as cartoon characters (not portraits). Only once: every film after this uses them.")) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(cast, id: \.key) { person in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.name)
                            if let role = person.role {
                                Text(role).font(.caption).foregroundStyle(Paper.muted)
                            }
                        }
                        .frame(width: 110, alignment: .leading)
                        TextField(String(localized: "Add a line (optional), like: always wears a bucket hat"),
                                  text: Binding(get: { wishes[person.key] ?? "" }, set: { wishes[person.key] = $0 }))
                            .textFieldStyle(.paper)
                            .accessibilityIdentifier("film.cast.wish")
                    }
                    .padding(.vertical, 8)
                    Divider()
                }
                let addable: [String] = candidates.filter { !friends.contains($0) }
                if !addable.isEmpty, cast.count < Self.castLimit {
                    Menu {
                        ForEach(addable, id: \.self) { name in
                            Button(name) { friends.append(name) }
                        }
                    } label: {
                        Label(String(format: String(localized: "Add someone often in this chapter (up to %lld)"), Self.castLimit), systemImage: "plus.circle")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .fixedSize()
                    .padding(.top, 10)
                    .accessibilityIdentifier("film.cast.add")
                }
            }
        } footer: {
            Text(String(localized: "About 15 to 25 minutes. You'll both be told when they're ready."))
                .font(.callout)
                .foregroundStyle(Paper.muted)
            Spacer(minLength: 12)
            Button(String(localized: "Cancel"), action: onClose)
                .keyboardShortcut(.cancelAction)
            Button(String(localized: "Draw the Characters")) {
                let note: String = Self.note(cast.map(\.key), wishes: wishes)
                let container = modelContext.container
                Task { await director.drawCharacters(from: trip, title: title, note: note, container: container) }
                onClose()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("film.cast.start")
        }
        .frame(width: 580)
        .task {
            let container = modelContext.container
            let relations = PeopleRelationStore.relations()
            let trip = self.trip
            candidates = (try? await Task.detached(priority: .userInitiated) {
                try FilmPackager.castCandidates(trip, container: container, relations: relations)
            }.value) ?? []
        }
    }

    /// What the run reads: who to draw, by their names in the package, then
    /// each person's line.
    static func note(_ keys: [String], wishes: [String: String]) -> String {
        var lines: [String] = ["Draw: " + keys.joined(separator: ", ")]
        for key in keys {
            let wish: String = (wishes[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !wish.isEmpty { lines.append(key + ": " + wish) }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - The character card

/// The card that came back: a front view and a few faces of each character.
/// "That's it" keeps it for every film; "Redraw" asks again with a line.
struct FilmCharacterSheet: View {
    let trip: TimelineTrip
    let title: String
    var onClose: () -> Void
    @Environment(\.modelContext) private var modelContext
    @State private var wish = ""
    private let director = FilmDirector.shared

    var body: some View {
        let _ = director.revision
        PaperSheet(String(localized: "Here Is How AI Drew You"),
                   subtitle: String(localized: "The style changes with each film; how you look stays the same.")) {
            if let image = ImageDecoding.image(at: director.newCharacterPoster) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
                    // A decorative image is not an accessibility element; the card is.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "Character card"))
                    .accessibilityAddTraits(.isImage)
                    .accessibilityIdentifier("film.characters.card")
            } else {
                PaperEmptyState(symbol: "person.2", title: String(localized: "The card couldn't be shown"))
                    .frame(height: 240)
            }
        } footer: {
            TextField(String(localized: "Something to change? Add a line… (like: longer hair)"), text: $wish)
                .textFieldStyle(.paper)
                .frame(maxWidth: 330)
                .accessibilityIdentifier("film.characters.wish")
            Spacer(minLength: 12)
            Button(String(localized: "Redraw")) {
                let note: String = (director.characters.note.map { $0 + "\n" } ?? "") + "Change: " + wish
                let container = modelContext.container
                Task { await director.drawCharacters(from: trip, title: title, note: note, container: container) }
                onClose()
            }
            .disabled(wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("film.characters.redraw")
            Button(String(localized: "That's It")) {
                director.approveCharacters()
                onClose()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("film.characters.approve")
        }
        .frame(width: 700)
    }
}

/// Shown from Settings › Chapter Films so approved character cards can be
/// inspected or regenerated at any time without unlinking the relay.
struct FilmCharactersRedrawSheet: View {
    var onClose: () -> Void
    @Environment(\.modelContext) private var modelContext
    @State private var wish = ""
    private let director = FilmDirector.shared

    var body: some View {
        let _ = director.revision
        let isReviewingNew = director.characters.waitingForYes
        let posterURL = isReviewingNew ? director.newCharacterPoster : director.approvedCharacterPoster
        let sheetTitle = isReviewingNew
            ? String(localized: "Here Is How AI Drew You")
            : String(localized: "Characters")
        let sheetSubtitle = isReviewingNew
            ? String(localized: "The style changes with each film; how you look stays the same.")
            : String(localized: "Every film uses this character card. Redraw it anytime without disconnecting your relay.")
        PaperSheet(sheetTitle, subtitle: sheetSubtitle) {
            if let image = ImageDecoding.image(at: posterURL) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "Character card"))
                    .accessibilityAddTraits(.isImage)
                    .accessibilityIdentifier("film.characters.redraw.card")
            } else {
                PaperEmptyState(symbol: "person.2", title: String(localized: "The card couldn't be shown"))
                    .frame(height: 240)
            }
        } footer: {
            TextField(String(localized: "Something to change? Add a line… (like: longer hair)"), text: $wish)
                .textFieldStyle(.paper)
                .frame(maxWidth: 330)
                .accessibilityIdentifier("film.characters.redraw.wish")
            Spacer(minLength: 12)
            Button(String(localized: "Cancel"), action: onClose)
                .keyboardShortcut(.cancelAction)
            if isReviewingNew {
                Button(String(localized: "Redraw")) {
                    let note = wish
                    let container = modelContext.container
                    Task { await director.redrawCharacters(wish: note, container: container) }
                    onClose()
                }
                .disabled(director.characterStage != nil)
                .accessibilityIdentifier("film.characters.redraw.go")
                Button(String(localized: "That's It")) {
                    director.approveCharacters()
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("film.characters.redraw.approve")
            } else {
                Button(String(localized: "Redraw")) {
                    let note = wish
                    let container = modelContext.container
                    Task { await director.redrawCharacters(wish: note, container: container) }
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(director.characterStage != nil)
                .accessibilityIdentifier("film.characters.redraw.go")
            }
        }
        .frame(width: 700)
    }
}

// MARK: - Starting a film

/// "Make a film": the style (the last one used is picked) and something to
/// put in. Length and tone are Claude's to choose from what is there. "In
/// your own words" asks for a few sentences and a sample comes first; a
/// style kept from an earlier sample is a card like the others.
struct FilmStartSheet: View {
    static let lastStyleKey = "film.lastStyle"

    let trip: TimelineTrip
    let title: String
    var onClose: () -> Void
    @Environment(\.modelContext) private var modelContext
    @AppStorage(FilmStartSheet.lastStyleKey) private var lastStyle = FilmStyle.defaultID
    @State private var styleID = ""
    @State private var words = ""
    @State private var note = ""
    @State private var modelID = ""
    private let director = FilmDirector.shared

    private var ownWords: Bool { styleID == FilmCustomStyle.relayID }

    var body: some View {
        PaperSheet(String(localized: "Make a Film"),
                   subtitle: String(format: String(localized: "%@ · Its memories, replies, places and photos go to the chosen AI model and are cut like a vlog into a short film of about 50 seconds."), title)) {
            // Scrolls when the words and the note don't fit a small window,
            // so the buttons below always stay in sight.
            ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "Style")).font(.headline)
                FilmStyleGrid(styleID: $styleID, offersOwn: true)
                if ownWords {
                    Text(String(localized: "The look you want")).font(.headline)
                        .padding(.top, 6)
                    TextField(String(localized: "For example: like a child's coloured pencils in a squared exercise book, colour going over the lines"),
                              text: $words, axis: .vertical)
                        .lineLimit(2...4)
                        .textFieldStyle(.paper)
                        .accessibilityIdentifier("film.start.words")
                    Text(String(localized: "AI draws a sample for you first (about 5 to 10 minutes); make the whole film once you like it, or change the words and try again. Name a film or an artist and AI takes only the broad colours, lines and textures, never its characters."))
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Text(String(localized: "Something to put in")).font(.headline)
                    Spacer()
                    Text(String(localized: "Optional")).font(.caption).foregroundStyle(Paper.muted)
                }
                .padding(.top, 6)
                TextField(String(localized: "For example: the cat that stole the bun has to be in it"), text: $note)
                    .textFieldStyle(.paper)
                    .accessibilityIdentifier("film.start.note")
                FilmModelRow(
                    modelID: $modelID,
                    hint: String(localized: "You can make separate versions with different models for the same chapter; earlier versions stay so you can compare them."),
                    accessibilityID: "film.start.model"
                )
            }
            .padding(.bottom, 2)
            }
            .scrollBounceBehavior(.basedOnSize)
            // A sheet takes its content's height and never shrinks to the
            // window, so the scrolling part is held to what the window leaves.
            .frame(maxHeight: Self.roomForContent())
        } footer: {
            Text(ownWords ? String(localized: "Uses your relay's AI allowance · You'll both be told when it's done")
                          : String(localized: "Uses your relay's AI allowance · Writes the script first, for you to read"))
                .font(.callout)
                .foregroundStyle(Paper.muted)
            Spacer(minLength: 12)
            Button(String(localized: "Cancel"), action: onClose)
                .keyboardShortcut(.cancelAction)
            Button(ownWords ? String(localized: "Draw a Sample First") : String(localized: "Write the Script")) {
                let wish: String = note.trimmingCharacters(in: .whitespacesAndNewlines)
                let look: String = words.trimmingCharacters(in: .whitespacesAndNewlines)
                let container = modelContext.container
                let style = styleID
                let chosenModel: String? = modelID.isEmpty ? nil : modelID
                if ownWords {
                    Task { await director.sample(trip, title: title, words: look, note: wish.isEmpty ? nil : wish, model: chosenModel, container: container) }
                } else {
                    lastStyle = style
                    Task { await director.start(trip, title: title, style: style, note: wish.isEmpty ? nil : wish, model: chosenModel, container: container) }
                }
                onClose()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(styleID.isEmpty || (ownWords && words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            .accessibilityIdentifier("film.start.go")
        }
        .frame(width: 820)
        .onAppear(perform: begin)
    }

    /// The height the window leaves for the sheet's middle, below its title
    /// and above its buttons.
    private static func roomForContent() -> CGFloat {
        let window: CGFloat = NSApp.mainWindow?.contentLayoutRect.height ?? NSApp.keyWindow?.contentLayoutRect.height ?? 800
        return max(240, window - 190)
    }

    /// The last style used; after "Change the words", the sample's words.
    private func begin() {
        if modelID.isEmpty { modelID = director.studio.effectiveModelID ?? "" }
        let record = director.records[trip.id]
        if let record, record.sampleReady, let asked = record.sampleWords {
            styleID = FilmCustomStyle.relayID
            words = asked
            note = record.note ?? ""
            return
        }
        let known: Bool = FilmStyle.all.contains { $0.id == lastStyle } || director.folder.customStyle(lastStyle) != nil
        styleID = known ? lastStyle : FilmStyle.defaultID
    }
}

/// Compact per-run model picker shown in film sheets only when the relay offers
/// more than one model; changing it applies to this run without altering Settings.
struct FilmModelRow: View {
    @Binding var modelID: String
    var hint: String? = nil
    var accessibilityID: String
    private let studio = FilmStudio.shared

    var body: some View {
        if studio.hasMultipleModels {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    Text(String(localized: "Director model"))
                        .font(.headline)
                    Spacer(minLength: 12)
                    Picker(String(localized: "Director model"), selection: $modelID) {
                        ForEach(studio.availableModels) { model in
                            Text(verbatim: model.label).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    .accessibilityIdentifier(accessibilityID)
                }
                if let hint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 6)
        }
    }
}

// MARK: - Reading the script

/// The script, shot by shot, grouped as it will play: the opening, each
/// day, the ending. A subtitle is changed in place, a shot dragged to
/// another place in its group or taken out (⌘Z puts it back) without
/// waiting for Claude; a bigger change is one sentence and a rewrite.
/// Nothing is drawn until "Draw It Like This".
struct FilmScriptSheet: View {
    let trip: TimelineTrip
    let title: String
    let itemByID: [String: MediaItem]
    var onClose: () -> Void
    @Environment(\.modelContext) private var modelContext
    @State private var script: FilmScript?
    @State private var original: FilmScript?
    @State private var undo: [FilmScript] = []
    @State private var subtitleDrafts = FilmScriptSubtitleDrafts()
    @FocusState private var focusedSubtitle: FilmScriptSubtitleDrafts.Key?
    @State private var wish = ""
    @State private var modelID = ""
    private let director = FilmDirector.shared

    struct Group: Identifiable, Equatable {
        var id: String
        var key: String
        var title: String
        var detail: String
        var start: Int
        var shots: [FilmScript.Shot]

        var totalSeconds: Double {
            shots.reduce(0) { $0 + $1.seconds }
        }
    }

    var body: some View {
        PaperSheet(String(format: String(localized: "%@ · Script"), title), subtitle: summary) {
            VStack(alignment: .leading, spacing: 12) {
                if let script {
                    List {
                        ForEach(Self.groups(script)) { group in
                            Section {
                                ForEach(Array(group.shots.enumerated()), id: \.element.id) { offset, shot in
                                    row(shot, number: group.start + offset + 1)
                                }
                                .onMove { source, destination in
                                    move(source.map { group.start + $0 }, to: group.start + destination)
                                }
                            } header: {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(group.title).font(PaperType.heading).foregroundStyle(Paper.ink)
                                    if !group.detail.isEmpty {
                                        Text(group.detail).font(.caption).foregroundStyle(Paper.muted)
                                    }
                                    Spacer(minLength: 8)
                                    Text(Self.groupStats(group))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Paper.muted)
                                }
                            }
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .background(Paper.canvas)
                    .accessibilityIdentifier("film.script.list")
                } else {
                    WaitingIndicator()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                FilmModelRow(modelID: $modelID, accessibilityID: "film.script.model")
                HStack(spacing: 10) {
                    TextField(String(localized: "For a bigger change, write one line and AI rewrites the script (like: more food on day two)"), text: $wish)
                        .textFieldStyle(.paper)
                        .accessibilityIdentifier("film.script.wish")
                    Button(String(localized: "Rewrite the Script")) {
                        let line: String = wish.trimmingCharacters(in: .whitespacesAndNewlines)
                        let container = modelContext.container
                        let chosenModel: String? = modelID.isEmpty ? nil : modelID
                        keep()
                        Task { await director.rewrite(trip, wish: line, model: chosenModel, container: container) }
                        onClose()
                    }
                    .disabled(wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("film.script.rewrite")
                }
                // ⌘Z puts back the last deleted or moved shot.
                Button(String(localized: "Undo")) { stepBack() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(undo.isEmpty)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        } footer: {
            Text(String(localized: "Drawing and putting it together take about 20 to 40 minutes. You'll both be told when it's done."))
                .font(.callout)
                .foregroundStyle(Paper.muted)
            Spacer(minLength: 12)
            Button(String(localized: "Close, Read Later")) {
                keep()
                onClose()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("film.script.later")
            Button(String(localized: "Draw It Like This")) {
                keep()
                let container = modelContext.container
                let chosenModel: String? = modelID.isEmpty ? nil : modelID
                let editedScript = script
                Task { await director.draw(trip, script: editedScript, model: chosenModel, container: container) }
                onClose()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(script?.shots.isEmpty ?? true)
            .accessibilityIdentifier("film.script.draw")
        }
        .frame(minWidth: 760, idealWidth: 840, minHeight: 520, idealHeight: 620)
        .onAppear {
            script = director.folder.script(trip.id)
            original = script
            subtitleDrafts.clear()
            if modelID.isEmpty {
                modelID = director.records[trip.id]?.model ?? director.studio.effectiveModelID ?? ""
            }
        }
        .onChange(of: focusedSubtitle) { previous, _ in
            if let previous {
                commitSubtitle(previous)
            }
        }
        .onDisappear {
            keep()
        }
    }

    private var summary: String {
        guard let script else { return "" }
        let style: String = FilmStyle.name(director.records[trip.id]?.style ?? script.style ?? FilmStyle.defaultID)
        let seconds: Int = Int(script.shots.reduce(0) { $0 + $1.seconds }.rounded())
        return String(format: String(localized: "%@ · %lld seconds · %lld shots · Click a subtitle to change it, drag to reorder, × to take a shot out"),
                      style, seconds, script.shots.count)
    }

    static func groups(_ script: FilmScript) -> [Group] {
        var result: [Group] = []
        let cards: [Int: FilmScript.Day] = Dictionary(script.days.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, shot) in script.shots.enumerated() {
            let key: String = shot.part == "day" ? "day-\(shot.day ?? 0)" : (shot.part == "ending" ? "ending" : "opening")
            if result.last?.key == key {
                result[result.count - 1].shots.append(shot)
            } else {
                let name: String
                switch key {
                case "ending": name = String(localized: "Ending")
                case "opening": name = String(localized: "Opening")
                default: name = String(format: String(localized: "Day %lld"), shot.day ?? 0)
                }
                var detail: String = ""
                if let day = shot.day, let card = cards[day], !card.card.isEmpty { detail = card.card }
                result.append(Group(id: key + "-\(index)", key: key, title: name, detail: detail, start: index, shots: [shot]))
            }
        }
        return result
    }

    static func groupStats(_ group: Group) -> String {
        let count: String = String(localized: "\(group.shots.count) shots")
        let seconds: String = String(format: String(localized: "%@ s"),
                                     group.totalSeconds.formatted(.number.precision(.fractionLength(0...1))))
        return "\(count) · \(seconds)"
    }

    private func row(_ shot: FilmScript.Shot, number: Int) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "line.3.horizontal")
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .accessibilityHidden(true)
            Text(verbatim: "\(number)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Paper.muted)
                .frame(width: 20, alignment: .trailing)
            HStack(spacing: 3) {
                let recordPhotos = director.records[trip.id]?.photos ?? [:]
                let orderedItemIDs = trip.orderedItems.map(\.id)
                ForEach(shot.photos.prefix(2), id: \.self) { name in
                    if let mediaID = FilmScriptPhotoResolver.mediaID(
                        forPackageKey: name,
                        recordPhotos: recordPhotos,
                        orderedItemIDs: orderedItemIDs
                    ),
                       let source = FilmScriptPhotoResolver.thumbnailSource(
                        mediaID: mediaID,
                        item: itemByID[mediaID],
                        hasCachedThumbnail: ThumbnailCache.shared.cachedImage(for: mediaID, width: 88, height: 60) != nil
                       ) {
                        ThumbnailView(source: source, width: 88, height: 60)
                            .frame(width: 44, height: 30)
                            .clipShape(RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous))
                    }
                }
            }
            .frame(width: 94, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(shot.draw)
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
                if shot.subtitles.isEmpty {
                    Text(String(localized: "(no subtitle)"))
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.muted)
                }
                ForEach(Array(shot.subtitles.enumerated()), id: \.offset) { index, subtitle in
                    subtitleLine(shot: shot, index: index, subtitle: subtitle)
                }
            }
            Spacer(minLength: 8)
            Text(String(format: String(localized: "%@ s"), shot.seconds.formatted(.number.precision(.fractionLength(0...1)))))
                .font(.callout.monospacedDigit())
                .foregroundStyle(Paper.muted)
            FilmScriptDeleteShotButton {
                change { $0.deleteShot(shot.id) }
            }
        }
        .padding(.vertical, 4)
        // A row of its own, so its × and subtitles keep their identifiers.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("film.script.shot")
    }

    private func subtitleLine(shot: FilmScript.Shot, index: Int, subtitle: FilmScript.Subtitle) -> some View {
        let fromA: Bool = subtitle.by == "A"
        let isOwn: Bool = fromA == (director.studio.link?.isOwner ?? true)
        let wasQuote: Bool = original?.shots.first(where: { $0.id == shot.id })?.subtitles.dropFirst(index).first?.quote != nil
        let key = FilmScriptSubtitleDrafts.Key(shotID: shot.id, index: index)
        return HStack(spacing: 7) {
            Text(AuthorNames.label(isOwn: isOwn))
                .font(.caption.weight(.medium))
                .foregroundStyle(isOwn ? Paper.accent : Paper.partner)
                .paperChip()
            TextField(String(localized: "Subtitle"), text: Binding(
                get: { subtitleDrafts.text(for: key, fallback: subtitle.text) },
                set: { text in
                    // Keep raw keystrokes (including trailing spaces) in the
                    // draft until submit or focus leaves the field.
                    subtitleDrafts.setDraft(text, for: key)
                }
            ))
            .textFieldStyle(.plain)
            .font(PaperType.memory)
            .focused($focusedSubtitle, equals: key)
            .onSubmit {
                commitSubtitle(key)
            }
            .accessibilityIdentifier("film.script.subtitle")
            if subtitle.quote != nil {
                Text(String(localized: "Their own words")).font(.caption).foregroundStyle(Paper.muted)
            } else if wasQuote {
                Text(String(localized: "Changed")).font(.caption).foregroundStyle(Paper.muted)
            }
        }
    }

    private func commitSubtitle(_ key: FilmScriptSubtitleDrafts.Key) {
        guard var current = script else { return }
        let before = current
        if subtitleDrafts.commit(key, into: &current) {
            undo.append(before)
            script = current
            director.save(current, for: trip.id)
        }
    }

    private func move(_ source: [Int], to destination: Int) {
        change { $0.moveShots(from: source, to: destination) }
    }

    private func change(_ edit: (inout FilmScript) -> Void) {
        guard var current = script else { return }
        _ = subtitleDrafts.commitAll(into: &current)
        undo.append(current)
        edit(&current)
        script = current
        keep()
    }

    private func stepBack() {
        guard let last = undo.popLast() else { return }
        subtitleDrafts.clear()
        script = last
        director.save(last, for: trip.id)
    }

    private func keep() {
        guard var current = script else { return }
        let before = current
        if subtitleDrafts.commitAll(into: &current) {
            undo.append(before)
            script = current
        }
        director.save(current, for: trip.id)
    }
}

/// Holds in-progress subtitle text while typing in `FilmScriptSheet` so
/// trailing spaces in multi-word subtitles are preserved mid-keystroke and
/// trimmed only when committed.
struct FilmScriptSubtitleDrafts: Equatable {
    struct Key: Hashable {
        let shotID: String
        let index: Int
    }

    private var drafts: [Key: String] = [:]

    func text(for key: Key, fallback: String) -> String {
        drafts[key] ?? fallback
    }

    mutating func setDraft(_ text: String, for key: Key) {
        drafts[key] = text
    }

    @discardableResult
    mutating func commit(_ key: Key, into script: inout FilmScript) -> Bool {
        guard let text = drafts.removeValue(forKey: key) else { return false }
        let before = script
        script.setSubtitle(shot: key.shotID, index: key.index, text: text)
        return script != before
    }

    @discardableResult
    mutating func commitAll(into script: inout FilmScript) -> Bool {
        guard !drafts.isEmpty else { return false }
        let pending = drafts
        drafts.removeAll()
        let before = script
        for (key, text) in pending {
            script.setSubtitle(shot: key.shotID, index: key.index, text: text)
        }
        return script != before
    }

    mutating func clear() {
        drafts.removeAll()
    }
}

/// Resolves package photo keys (`p001`, `p002`, …) in `FilmScriptSheet` back to
/// local or partner-synced `ThumbnailSource`s so shared scripts display shot
/// thumbnails on the partner's Mac even when local originals and `record.photos`
/// are absent.
enum FilmScriptPhotoResolver {
    static func mediaID(
        forPackageKey key: String,
        recordPhotos: [String: String],
        orderedItemIDs: [String]
    ) -> String? {
        if let mapped = recordPhotos[key], !mapped.isEmpty {
            return mapped
        }
        guard let index = packageIndex(for: key), orderedItemIDs.indices.contains(index) else {
            return nil
        }
        return orderedItemIDs[index]
    }

    static func packageIndex(for key: String) -> Int? {
        let stem = key.split(separator: ".").first.map(String.init) ?? key
        guard stem.hasPrefix("p"), let oneBased = Int(stem.dropFirst()), oneBased >= 1 else {
            return nil
        }
        return oneBased - 1
    }

    static func thumbnailSource(
        mediaID: String,
        item: MediaItem?,
        previewFiles: SharedPreviewFiles? = SharedPreviewFiles.standard,
        hasCachedThumbnail: Bool = false
    ) -> ThumbnailSource? {
        if let item {
            let base = ThumbnailSource(item: item)
            if base.sharedPreview != nil || base.photosLocalIdentifier != nil || base.bookmark != nil {
                return base
            }
            if let preview = SharedPreviewFiles.presence.validatedURL(mediaID: item.id, in: previewFiles) {
                return ThumbnailSource(
                    id: item.id,
                    photosLocalIdentifier: nil,
                    bookmark: nil,
                    sharedPreview: preview,
                    isSyncedPhoto: true
                )
            }
            return base
        }
        if let preview = SharedPreviewFiles.presence.validatedURL(mediaID: mediaID, in: previewFiles) {
            return ThumbnailSource(
                id: mediaID,
                photosLocalIdentifier: nil,
                bookmark: nil,
                sharedPreview: preview,
                isSyncedPhoto: true
            )
        }
        if hasCachedThumbnail {
            return ThumbnailSource(id: mediaID, isSyncedPhoto: true)
        }
        return nil
    }
}

private struct FilmScriptDeleteShotButton: View {
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isHovered ? Paper.ink : Paper.muted)
                .frame(width: 24, height: 24)
                .background(isHovered ? Paper.wellHover : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(Motion.animation(Motion.settle, reduceMotion: reduceMotion), value: isHovered)
        .help(String(localized: "Take this shot out"))
        .accessibilityLabel(String(localized: "Take this shot out"))
        .accessibilityIdentifier("film.script.delete")
    }
}
