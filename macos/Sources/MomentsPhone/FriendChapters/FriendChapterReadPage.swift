import CoreGraphics
import MomentsCore
import SwiftUI
import UIKit

/// One chapter with friends (approved mock-ups p09, p10, p48, and p11, p20,
/// p36 for what is missing, gone or offline): its cover, the words about all
/// of it, then the photos by day and time, each with who added it and what
/// everybody wrote, where this person writes (p18 to p23, p33, p34, p38, p44)
/// and adds photos (p12 to p14, p35), too. Its people are at the top right
/// (`FriendPeopleSheet`).
struct FriendChapterReadPage: View {
    /// Stays while the page goes away, after the host let go of it.
    @State private var model: FriendReadingModel?
    private let host = FriendChaptersHost.shared
    @Environment(PhoneRouter.self) private var router: PhoneRouter?
    /// Until the large photo is all the way back in its place.
    @State private var isPhotoOpen = false

    init() { _model = State(initialValue: FriendChaptersHost.shared.reading) }

    var body: some View {
        ZStack {
            Paper.canvas.ignoresSafeArea()
            if let model, host.isShown, !model.isForgotten { FriendChapterReadContent(model: model, isPhotoOpen: $isPhotoOpen, onBack: leave) }
        }
        .modifier(FriendReadingFollowing(model: model))
        .background {
            FriendPageArrival { (place: FriendClosedPage.Place) in
                if let model { host.page(model, isNow: place) }
            }
            .accessibilityHidden(true)
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .onChange(of: mayLeave, initial: true) { (_: Bool, now: Bool) in
            if now { leave() }
        }
    }

    /// Closed, or somebody else is signed in: then at once, with the photo.
    private var mayLeave: Bool { host.reading == nil && (!isPhotoOpen || model?.isForgotten != false) }

    private func leave() { router?.chaptersPath.removeAll(where: \.isFriendChapter) }
}

/// `onAppear` comes when the page starts to open; UIKit also says when it has
/// arrived, and when it starts to go or a photo covers it.
private struct FriendPageArrival: UIViewControllerRepresentable {
    let onChange: (FriendClosedPage.Place) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) { controller.onChange = onChange }

    final class Controller: UIViewController {
        var onChange: ((FriendClosedPage.Place) -> Void)?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            onChange?(.open)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            onChange?(.moving)
        }
    }
}

private struct FriendChapterReadContent: View {
    let model: FriendReadingModel
    @Binding var isPhotoOpen: Bool
    let onBack: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var photoZoom
    @State private var window = ChapterReadWindowMetrics.current()
    @State private var isCollapsed = false
    @State private var note: FriendReadingModel.Note?
    @State private var opened: FriendOpenedPhoto?
    @State private var wantsPhotos = false
    @State private var wantsToBring = false
    @State private var showsPeople = false
    @State private var wantsMyWords = false

    private static let space = "friends.read.scroll"

    var body: some View {
        ZStack(alignment: .top) {
            ScrollViewReader { (scroll: ScrollViewProxy) in
                chapter
                    .onChange(of: model.arrived) { (_: FriendPhotoID?, arrived: FriendPhotoID?) in
                        guard let row = row(of: arrived) else { return }
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { scroll.scrollTo(row, anchor: .center) }
                    }
            }
            topBar
        }
        .background(Paper.canvas.ignoresSafeArea())
        .friendNote(of: model, isAtTop: !isCollapsed, shown: $note)
        .friendAdding(model, isAsked: $wantsPhotos)
        .friendBringing(model, isAsked: $wantsToBring)
        .friendWriting(model, isOverPhoto: false)
        .friendStayQuestion(model, isHere: !showsPeople)
        .sheet(isPresented: $showsPeople, onDismiss: openMyWords) {
            FriendPeopleSheet(model: model) { showsPeople = false } openMyWords: {
                wantsMyWords = true
                showsPeople = false
            }
        }
        .friendMyWords(over: model)
        .onChange(of: showsPeople) { (_: Bool, shown: Bool) in if !shown { model.stay?.hideLeaving() } }
        .onChange(of: model.isGone) { (_: Bool, isGone: Bool) in if isGone { showsPeople = false } }
        .onDisappear { if !showsPeople, opened == nil { model.stay?.hideLeaving() } }
        .fullScreenCover(item: $opened, onDismiss: { isPhotoOpen = opened != nil }) { (photo: FriendOpenedPhoto) in
            FriendPhotoPage(model: model, opened: $opened, first: photo, zoom: photoZoom)
        }
    }

    /// Once the list of people is gone.
    private func openMyWords() {
        guard wantsMyWords else { return }
        wantsMyWords = false
        if !model.isGone { FriendChaptersHost.shared.openMyWords() }
    }

    private var chapter: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                cover
                VStack(alignment: .leading, spacing: 12) {
                    if let note { noteCard(note) }
                    if let people = model.people { FriendPeopleCards(people: people, isOnPage: true) }
                    if let stay = model.stay { FriendStayCards(stay: stay) }
                    if let notice = model.writing?.photoNotice { photoNotice(notice) }
                    if let page = model.page {
                        ForEach(page.opening) { (words: FriendChapterPage.Words) in wordsRow(words) }
                        unsent(at: nil)
                        if model.writing?.mayWrite == true { chapterButtons }
                    } else if let writing = model.writing, !model.wordsWithoutPage.isEmpty {
                        rows(model.wordsWithoutPage, writing)
                    } else if model.isReading {
                        WaitingIndicator()
                            .frame(maxWidth: .infinity, minHeight: 200)
                            .accessibilityIdentifier("friends.read.waiting")
                    }
                }
                .padding(.top, 14)
                .padding(.horizontal, PhoneMetrics.screenInset)
                if let page = model.page { days(page) }
            }
            .padding(.bottom, 32)
        }
        .coordinateSpace(name: Self.space)
        .ignoresSafeArea(.container, edges: .top)
        .accessibilityIdentifier("friends.read")
    }

    // MARK: Top

    private var cover: some View {
        let space: String = Self.space
        let safeTop: Double = window.safeTop
        let reduce: Bool = reduceMotion
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: model.title)
                .font(PaperType.hero)
                .lineLimit(3)
                .minimumScaleFactor(0.75)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("friends.read.title")
            if let page = model.page {
                Group {
                    Text(verbatim: FriendWords.range(page))
                        .accessibilityIdentifier("friends.read.range")
                    if let starter = FriendWords.starter(page) { Text(verbatim: starter) }
                }
                .font(.footnote.weight(.medium).monospacedDigit())
            }
        }
        .foregroundStyle(.white)
        .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, PhoneMetrics.textInset)
        .padding(.top, CGFloat(safeTop) + PhoneMetrics.control + 20)
        .padding(.bottom, 20)
        .frame(
            maxWidth: .infinity, minHeight: CGFloat(ChapterReadCoverMetrics.height(forScreenHeight: window.height)), alignment: .bottomLeading
        )
        .background {
            ZStack {
                Paper.well
                if let photo = model.page == nil ? model.card.cover : model.page?.cover {
                    FriendReadingPicture(model: model, photo: photo, tellsFailure: false)
                        .id(photo)
                        .visualEffect { content, proxy in
                            let top: Double = Double(proxy.frame(in: .scrollView).minY)
                            return content.offset(y: CGFloat(ChapterReadCoverMetrics.parallaxOffset(minY: top, reduceMotion: reduce)))
                        }
                }
                LinearGradient(
                    stops: [
                        .init(color: Paper.shadow.opacity(0.28), location: 0),
                        .init(color: .clear, location: 0.28),
                        .init(color: .clear, location: 0.48),
                        .init(color: Paper.shadow.opacity(0.56), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .accessibilityHidden(true)
        }
        .clipped()
        .onGeometryChange(for: Bool.self) { (proxy: GeometryProxy) -> Bool in
            ChapterReadCoverMetrics.isHeaderCollapsed(coverMaxY: Double(proxy.frame(in: .named(space)).maxY), safeTop: safeTop)
        } action: { (collapsed: Bool) in
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { isCollapsed = collapsed }
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            PhoneGlassButton("Back", symbol: "chevron.backward", glass: isCollapsed ? .regular : .onPhoto, iconOnly: true, action: onBack)
                .fixedSize()
                .accessibilityIdentifier("friends.read.back")
            Spacer(minLength: 0)
            if model.people != nil || model.stay != nil {
                let count: String = FriendWords.people(model.people?.count ?? model.list?.count ?? model.card.people.count)
                PhoneGlassButton(count, symbol: "person.2", glass: isCollapsed ? .regular : .onPhoto, iconOnly: isCollapsed) { showsPeople = true }
                    .fixedSize()
                    .accessibilityIdentifier("friends.people")
            }
        }
        .overlay {
            if isCollapsed {
                Text(verbatim: model.title)
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .padding(.horizontal, PhoneMetrics.control + 10)
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset)
        .padding(.vertical, 8)
    }

    private func noteCard(_ note: FriendReadingModel.Note) -> some View {
        let words = FriendWords.note(note, mayWrite: model.writing?.mayWrite == true)
        return FriendNoteCard(symbol: words.symbol, title: Text(verbatim: words.title), message: words.detail.map { Text(verbatim: $0) }) {
            if note.canRetry {
                FriendNoteAction(Text("Try again", tableName: "Friends"), id: "friends.read.retry") { await model.refresh() }
            }
        }
        .transition(.opacity)
        .accessibilityIdentifier("friends.read.note")
    }

    /// Photos that somebody was sending when it was interrupted. Nothing goes
    /// on by itself.
    private func photoNotice(_ notice: FriendWritingModel.PhotoNotice) -> some View {
        let words = FriendWords.notice(notice)
        return FriendNoteCard(symbol: "clock", title: Text(verbatim: words.title), message: Text(verbatim: words.detail)) {
            if notice.state == .unanswered {
                FriendNoteAction(Text(verbatim: FriendWords.check), id: "friends.interrupted.check") { await model.writing?.check() }
            } else {
                FriendNoteAction(Text("Hide this", tableName: "Friends"), id: "friends.interrupted.hide") { model.writing?.hidePhotoNotice() }
            }
        }
        .accessibilityIdentifier("friends.interrupted")
    }

    // MARK: Days

    private func rows(of day: FriendChapterPage.Day) -> [FriendChapterPage.Row] {
        day.rows(inPairs: !dynamicTypeSize.isAccessibilitySize, alone: model.writing?.photosWithUnsent ?? [])
    }

    private func row(of photo: FriendPhotoID?) -> String? {
        guard let photo, let page = model.page else { return nil }
        for day in page.days {
            if let row = rows(of: day).first(where: { $0.photos.contains { $0.photo == photo } }) { return row.id }
        }
        return nil
    }

    /// Built only as they come by: a chapter may hold many photos.
    private func days(_ page: FriendChapterPage) -> some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(page.days) { (day: FriendChapterPage.Day) in
                heading(day)
                ForEach(rows(of: day)) { (row: FriendChapterPage.Row) in
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(row.photos) { (photo: FriendChapterPage.Photo) in block(photo, isAlone: row.photos.count == 1) }
                    }
                }
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset)
    }

    private func heading(_ day: FriendChapterPage.Day) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: FriendWords.day(day))
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
            if day.count > 0 {
                Text(verbatim: FriendWords.photos(day.count))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(Paper.muted)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 20)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("friends.read.day")
    }

    private func block(_ photo: FriendChapterPage.Photo, isAlone: Bool) -> some View {
        let caption: String = FriendWords.caption(photo)
        let hasUnsent: Bool = photo.photo.map { model.writing?.photosWithUnsent.contains($0) == true } ?? false
        return VStack(alignment: .leading, spacing: 8) {
            if photo.look == .removed, let id = photo.photo, let areThere = model.writing?.removedMeanwhile(id) {
                FriendNoteCard(
                    symbol: "info.circle", title: Text("The photo was removed while you were writing", tableName: "Friends"),
                    message: areThere ? Text("Your words are here with the others.", tableName: "Friends") : nil
                ) {}
                    .accessibilityIdentifier("friends.read.removedMeanwhile")
            }
            tile(photo, isAlone: isAlone, caption: caption)
            if !caption.isEmpty {
                Text(verbatim: caption)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    // The photo itself says it to VoiceOver.
                    .accessibilityHidden(true)
            }
            if !photo.words.isEmpty || hasUnsent {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(photo.words) { (words: FriendChapterPage.Words) in wordsRow(words) }
                    if hasUnsent { unsent(at: photo.photo) }
                    if photo.look == .picture, let id = photo.photo, model.writing?.mayWrite == true { writeUnder(id) }
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func tile(_ photo: FriendChapterPage.Photo, isAlone: Bool, caption: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.photo, style: .continuous)
        let ratio: CGFloat = isAlone ? 358 / 230 : 174 / 120
        if photo.look == .picture, let id = photo.photo {
            Button {
                isPhotoOpen = true
                opened = FriendOpenedPhoto(id: photo.id)
            } label: {
                FriendReadingPicture(model: model, photo: id)
                    .aspectRatio(ratio, contentMode: .fit)
                    .clipShape(shape)
                    .contentShape(shape)
                    .matchedTransitionSource(id: photo.id, in: photoZoom) { source in
                        source.clipShape(shape)
                    }
            }
            .buttonStyle(ChapterCardButtonStyle())
            .accessibilityLabel(Text(verbatim: caption.isEmpty ? String(localized: "Photo") : caption))
            .accessibilityIdentifier("friends.read.photo")
        } else {
            FriendGapTile(look: photo.look, ratio: dynamicTypeSize.isAccessibilitySize ? nil : ratio, radius: PhoneRadius.photo)
        }
    }

    // MARK: Words

    private static let faceSide: CGFloat = 32

    private func wordsRow(_ words: FriendChapterPage.Words) -> some View {
        FriendWordsRow(
            words: words, faceSide: Self.faceSide, nameFont: .footnote,
            onEdit: model.writing?.mayEdit(words) == true ? { model.writing?.edit(words) } : nil,
            onTakeOut: model.writing?.mayTakeOut(words) == true ? { model.writing?.takeOut($0) } : nil
        )
    }

    @ViewBuilder
    private func unsent(at photo: FriendPhotoID?) -> some View {
        if let writing = model.writing {
            rows(writing.unsent(at: photo), writing)
        }
    }

    private func rows(_ unsent: [FriendWritingModel.Unsent], _ writing: FriendWritingModel) -> some View {
        ForEach(unsent) { (words: FriendWritingModel.Unsent) in
            FriendUnsentRow(words: words, writing: writing, faceSide: Self.faceSide, nameFont: .footnote)
        }
    }

    /// Beside each other, or below where the text is large.
    private var chapterButtons: some View {
        PhoneStampFlowLayout(spacing: 10, rowSpacing: 8) {
            chapterButton(FriendWords.writeMore, symbol: "pencil", id: "friends.write.chapter") { model.writing?.write(at: nil) }
            Group {
                chapterButton(FriendWords.addPhotos, symbol: "plus", id: "friends.add") { wantsPhotos = true }
                chapterButton(FriendWords.bring, symbol: "book.closed", id: "friends.bring") { wantsToBring = true }
            }
            .disabled(model.writing?.mayAddPhotos != true)
            .opacity(model.writing?.mayAddPhotos == true ? 1 : 0.45)
        }
    }

    private func chapterButton(_ title: String, symbol: String, id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Paper.accent)
                .padding(.horizontal, 16)
                .frame(minHeight: PhoneMetrics.control)
                .background(Paper.well, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func writeUnder(_ photo: FriendPhotoID) -> some View {
        Button { model.writing?.write(at: photo) } label: {
            Label(FriendWords.writeMore, systemImage: "pencil")
                .font(.subheadline)
                .foregroundStyle(Paper.accent)
                .frame(minHeight: PhoneMetrics.control)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Under the words, not the faces.
        .padding(.leading, Self.faceSide + 14)
        .accessibilityIdentifier("friends.write.photo")
    }
}
