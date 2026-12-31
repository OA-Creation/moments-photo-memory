// high-risk: sharing: which words and photos a person brings, and under which photo, as both apps show it
import MomentsCore
import SwiftUI

/// Which words go under which photo, and which photos go along (p16, m11).
struct FriendBringList: View {
    let model: FriendReadingModel
    let flow: FriendBringFlow
    /// "Which photo is this about?" is open for this one.
    @Binding var placing: FriendBringChoice.Row?
    @State private var asked: FriendBringChoice.Line?

    var body: some View {
        if let choice = flow.choice {
            VStack(alignment: .leading, spacing: 16) {
                if flow.hasChanged {
                    FriendBringNote(fact: FriendAddFact(
                        id: "changed", symbol: "info.circle", title: String(localized: "These words were changed elsewhere", table: "Friends")
                    ))
                }
                if !choice.failed.isEmpty { FriendBringNote(fact: .notLoaded(choice.failed.count)) }
                group(FriendWords.whichPhoto, id: "undecided", choice.rows.filter { $0.target == nil })
                group(
                    String(localized: "At the start of the chapter", table: "Friends"), id: "start",
                    choice.rows.filter { $0.target == .chapter }, lines: choice.chapterLines
                )
                group(String(localized: "Under photos already here", table: "Friends"), id: "here", choice.rows.filter(\.isUnderPhoto))
                group(FriendWords.onlyMine, id: "mine", choice.rows.filter { $0.target == .new })
            }
            .disabled(flow.page != .choose)
            .alert(Text(verbatim: FriendWords.notKnown), isPresented: isAsked, presenting: asked) { (line: FriendBringChoice.Line) in
                Button(FriendWords.add) { flow.toggle(word: line.id, isNotThere: true) }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: { (line: FriendBringChoice.Line) in
                Text(verbatim: line.text)
            }
        }
    }

    private var isAsked: Binding<Bool> { Binding(get: { asked != nil }, set: { (shown: Bool) in if !shown { asked = nil } }) }

    @ViewBuilder
    private func group(_ title: String, id: String, _ rows: [FriendBringChoice.Row], lines: [FriendBringChoice.Line] = []) -> some View {
        if !rows.isEmpty || !lines.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: title)
                    .font(FriendBringSize.title.weight(.semibold))
                    .foregroundStyle(Paper.muted)
                    .padding(.horizontal, 12)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("friends.bring.group.\(id)")
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines) { (line: FriendBringChoice.Line) in
                        if line.id != lines.first?.id { rule }
                        word(line, mayTick: true)
                            .padding(.vertical, 12)
                    }
                    ForEach(rows) { (row: FriendBringChoice.Row) in
                        if !lines.isEmpty || row.id != rows.first?.id { rule }
                        FriendBringRow(model: model, flow: flow, row: row, onPlace: { placing = row }) { (line: FriendBringChoice.Line, mayTick: Bool) in
                            word(line, mayTick: mayTick)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .friendGroup()
            }
        }
    }

    private var rule: some View { Rectangle().fill(Paper.rule).frame(height: 1) }

    /// The whole text: what goes out is what they see here.
    private func word(_ line: FriendBringChoice.Line, mayTick: Bool) -> some View {
        let note: String? = switch line.state {
        case .free: nil
        case .already: String(localized: "Added to chapters", table: "Friends")
        case .maybe: FriendWords.notKnown
        }
        return Button {
            if line.state == .maybe, !line.isTicked { asked = line } else { flow.toggle(word: line.id) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: line.text)
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.ink)
                    if let note {
                        Text(verbatim: note)
                            .font(FriendBringSize.detail)
                            .foregroundStyle(Paper.muted)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if mayTick, line.state != .already { FriendTick(isOn: line.isTicked, isOnPicture: false).imageScale(.large) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!mayTick || line.state == .already)
        .accessibilityLabel(Text(verbatim: [line.text, note].compactMap { $0 }.joined(separator: ", ")))
        .modifier(FriendTicked(isOn: line.isTicked))
        .accessibilityIdentifier("friends.bring.word")
    }
}

private extension FriendBringChoice.Row {
    var isUnderPhoto: Bool { if case .photo = target { true } else { false } }
}

/// One photo with the words under it: the one in the chapter where they go, or
/// this person's own.
private struct FriendBringRow<Word: View>: View {
    let model: FriendReadingModel
    let flow: FriendBringFlow
    let row: FriendBringChoice.Row
    let onPlace: () -> Void
    @ViewBuilder let word: (FriendBringChoice.Line, Bool) -> Word

    /// Its words can't go without it.
    private var mayTick: Bool { row.target == .new ? row.isTicked : row.target != nil }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if row.target == .new, !row.lines.isEmpty {
                photo { picture.overlay(alignment: .bottomTrailing) { FriendTick(isOn: row.isTicked, isOnPicture: true).padding(3) } }
            } else {
                picture
            }
            VStack(alignment: .leading, spacing: 4) {
                if row.lines.isEmpty {
                    photo { withoutWords }
                } else {
                    ForEach(row.lines) { (line: FriendBringChoice.Line) in word(line, mayTick) }
                        .opacity(row.target == .new && !row.isTicked ? 0.45 : 1)
                    if row.target == .new { time }
                    if mayPlace { place }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var picture: some View {
        let side: CGFloat = FriendBringSize.picture
        if case .photo(let photo)? = row.target {
            FriendReadingPicture(model: model, photo: photo)
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: FriendBringSize.radius, style: .continuous))
                .id(photo)
                .accessibilityHidden(true)
        } else {
            FriendOwnPicture(id: row.id, side: side)
        }
    }

    private func photo(@ViewBuilder _ label: () -> some View) -> some View {
        Button { flow.toggle(photo: row.id) } label: { label().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: String(localized: "Photo") + ", " + FriendWords.moment(flow.choice?.time(of: row.id))))
            .modifier(FriendTicked(isOn: row.isTicked))
            .accessibilityIdentifier("friends.bring.photo")
    }

    private var time: some View {
        Text(verbatim: FriendWords.moment(flow.choice?.time(of: row.id)))
            .font(FriendBringSize.detail.monospacedDigit())
            .foregroundStyle(Paper.muted)
    }

    private var withoutWords: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("No words", tableName: "Friends")
                    .font(PaperType.comment)
                    .foregroundStyle(Paper.muted)
                time
                if row.isUnsure {
                    Text(verbatim: FriendWords.notKnown)
                        .font(FriendBringSize.detail)
                        .foregroundStyle(Paper.muted)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            FriendTick(isOn: row.isTicked, isOnPicture: false).imageScale(.large)
        }
        .frame(minHeight: FriendBringSize.picture)
    }

    /// Not for a photo that surely isn't there, as approved.
    private var mayPlace: Bool { row.target != .new || row.isPut || !row.candidates.isEmpty }

    private var place: some View {
        Button(action: onPlace) {
            Text(verbatim: row.target == nil
                ? String(localized: "Choose…", table: "Recent") : String(localized: "Choose another photo…", table: "Friends")
            )
            .font(FriendBringSize.detail)
            .foregroundStyle(Paper.accent)
            .frame(minHeight: FriendBringSize.target)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("friends.bring.place")
    }
}

// MARK: Which photo

/// "Which photo is this about?" (p17): the photos of the chapter, the most
/// likely ones first.
struct FriendBringPlaces: View {
    let model: FriendReadingModel
    let flow: FriendBringFlow
    let row: FriendBringChoice.Row
    @Binding var target: FriendBringChoice.Target?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(row.lines) { (line: FriendBringChoice.Line) in
                    Text(verbatim: line.text)
                        .font(PaperType.memory)
                        .foregroundStyle(Paper.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .friendGroup()
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: FriendBringSize.gap), count: FriendBringSize.columns),
                spacing: FriendBringSize.gap
            ) {
                ForEach(flow.choice?.photos(for: row.id) ?? [], id: \.self) { (photo: FriendPhotoID) in tile(photo) }
            }
            choice(String(localized: "Put it at the start of the chapter instead", table: "Friends"), symbol: "book.closed", .chapter, id: "start")
            if row.mayGoAlong { choice(FriendWords.onlyMine, symbol: "photo", .new, id: "mine") }
        }
    }

    private func tile(_ photo: FriendPhotoID) -> some View {
        let isOn: Bool = target == .photo(photo)
        return Button { target = .photo(photo) } label: {
            FriendReadingPicture(model: model, photo: photo)
                .aspectRatio(1, contentMode: .fit)
                .overlay(alignment: .bottomTrailing) {
                    if isOn { FriendTick(isOn: true, isOnPicture: true).padding(8) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: String(localized: "Photo") + ", " + FriendWords.moment(photo.time)))
        .modifier(FriendTicked(isOn: isOn))
        .accessibilityIdentifier("friends.bring.candidate")
    }

    private func choice(_ title: String, symbol: String, _ value: FriendBringChoice.Target, id: String) -> some View {
        Button { target = value } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if target == value { FriendTick(isOn: true, isOnPicture: false).imageScale(.large) }
            }
            .foregroundStyle(Paper.ink)
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .friendGroup()
        .modifier(FriendTicked(isOn: target == value))
        .accessibilityIdentifier("friends.bring.place.\(id)")
    }
}

// MARK: Only a part can go, and why not

/// What goes if not everything that was ticked can, or what didn't get in.
struct FriendBringRound: View {
    let flow: FriendBringFlow
    @AppStorage(AuthorNames.myNameKey) private var myName = ""

    var body: some View {
        if let round = flow.round {
            VStack(alignment: .leading, spacing: 14) {
                if flow.page != .confirm, let reason = FriendAddFact.reason(flow.trouble, starter: flow.starter, myName: myName) {
                    FriendBringNote(fact: reason)
                }
                Text(verbatim: FriendCounts.counts(photos: round.photos.count, texts: round.words.count))
                    .foregroundStyle(Paper.ink)
                    .monospacedDigit()
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("friends.bring.round")
                if !round.photos.isEmpty { pictures(round.photos) }
                if flow.page == .confirm { facts(round) }
            }
        }
    }

    private func pictures(_ photos: [String]) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 8) {
                ForEach(photos, id: \.self) { (id: String) in FriendOwnPicture(id: id, side: 96) }
            }
        }
        .frame(height: 96)
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func facts(_ round: FriendBringChoice.Round) -> some View {
        let failed: Int = flow.choice?.failed.count ?? 0
        let facts: [FriendAddFact] = round.photos.isEmpty
            ? (failed > 0 ? [.notLoaded(failed)] : [])
            : FriendAddFact.photos(when: (nil, nil), failed: failed, bytes: round.bytes, starter: flow.starter)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(facts) { (fact: FriendAddFact) in FriendBringNote(fact: fact) }
            if flow.left > 0 {
                Text("\(flow.left) left.", tableName: "Friends")
                    .font(FriendBringSize.detail.monospacedDigit())
                    .foregroundStyle(Paper.muted)
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("friends.bring.left")
            }
        }
    }
}

struct FriendBringPreparing: View {
    let done: Int
    let total: Int

    var body: some View {
        let current: Int = min(done + 1, max(total, 1))
        VStack(alignment: .leading, spacing: 12) {
            ProgressView(value: Double(min(done, total)), total: Double(max(total, 1)))
                .tint(Paper.accent)
            Text("Photo \(current) of \(total). Some have to be downloaded from iCloud first.", tableName: "Friends")
                .foregroundStyle(Paper.muted)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The library or the chapter couldn't be read, so nothing is offered.
struct FriendBringUnread: View {
    let flow: FriendBringFlow
    @AppStorage(AuthorNames.myNameKey) private var myName = ""

    var body: some View {
        FriendBringNote(
            fact: FriendAddFact.reason(flow.trouble, starter: flow.starter, myName: myName)
                ?? FriendAddFact(id: "unread", symbol: "exclamationmark.triangle", title: FriendWords.notEverything)
        )
    }
}
