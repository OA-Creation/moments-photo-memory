import CoreGraphics
import MomentsCore
import SwiftUI

/// One chapter with friends on the Mac (approved mock-up m09; what is
/// missing, gone or offline as on the iPhone): its cover, the words about
/// all of it, then a grid of photos for each day, each with who added it and
/// what everybody wrote, where this person writes and adds photos, too.
/// Its people are at the top right (`FriendPeopleButton`).
struct FriendChapterReadView: View {
    let model: FriendReadingModel
    private let host = FriendChaptersHost.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var note: FriendReadingModel.Note?
    @State private var isAtTop = true
    @State private var opened: FriendOpenedPhoto?
    @State private var pageSize: CGSize = .zero
    @State private var wantsPhotos = false
    @State private var wantsToBring = false

    init(model: FriendReadingModel) { self.model = model }

    var body: some View {
        ScrollViewReader { (scroll: ScrollViewProxy) in
            content
                .onChange(of: model.arrived) { (_: FriendPhotoID?, arrived: FriendPhotoID?) in
                    guard let arrived else { return }
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { scroll.scrollTo(arrived.name, anchor: .center) }
                }
        }
        .friendAdding(model, isAsked: $wantsPhotos)
        .friendBringing(model, isAsked: $wantsToBring)
    }

    private var content: some View {
        ScrollView {
            if host.isShown, !model.isForgotten {
                VStack(alignment: .leading, spacing: 14) {
                    if let stop = model.stop { FriendStopCards(stop: stop) }
                    cover
                    if let note { noteCard(note) }
                    if let people = model.people { FriendPeopleCards(people: people, isOnPage: true) }
                    if let stay = model.stay { FriendStayCards(stay: stay) }
                    if let notice = model.writing?.photoNotice { photoNotice(notice) }
                    if let page = model.page {
                        ForEach(page.opening) { (words: FriendChapterPage.Words) in wordsRow(words) }
                        unsent(at: nil)
                        if model.writing?.mayWrite == true {
                            HStack(spacing: 10) {
                                writeAboutChapter
                                addPhotos
                                bring
                            }
                        }
                        days(page)
                    } else if let writing = model.writing, !model.wordsWithoutPage.isEmpty {
                        rows(model.wordsWithoutPage, writing)
                    } else if model.isReading {
                        WaitingIndicator()
                            .frame(maxWidth: .infinity, minHeight: 200)
                            .accessibilityIdentifier("friends.read.waiting")
                    }
                }
                .padding(.horizontal, PaperMetrics.screenInset)
                .padding(.top, PaperMetrics.screenTopInset)
                .padding(.bottom, 32)
            }
        }
        .onScrollGeometryChange(for: Bool.self) { (scroll: ScrollGeometry) -> Bool in
            scroll.contentOffset.y + scroll.contentInsets.top < Self.coverHeight
        } action: { (_: Bool, now: Bool) in
            isAtTop = now
        }
        .onGeometryChange(for: CGSize.self) { (proxy: GeometryProxy) -> CGSize in
            proxy.size
        } action: { (size: CGSize) in
            pageSize = size
        }
        .background(Paper.canvas)
        .friendNote(of: model, isAtTop: isAtTop, shown: $note)
        .modifier(FriendReadingFollowing(model: model))
        .navigationTitle(model.isForgotten ? String(localized: "Chapters") : model.title)
        .navigationSubtitle("")
        .friendWriting(model, isOverPhoto: false)
        .toolbar {
            if model.people != nil || model.stay != nil, host.isShown, !model.isForgotten {
                ToolbarItem(placement: .primaryAction) { FriendPeopleButton(model: model) }
            }
        }
        .friendPeopleQuestion(model.people)
        .friendStayQuestion(model)
        .friendStopQuestion(model)
        .sheet(item: $opened) { (photo: FriendOpenedPhoto) in
            FriendPhotoSheet(model: model, first: photo.id, size: Self.sheetSize(in: pageSize)) { opened = nil }
        }
        .onAppear { host.page(model, isNow: .open) }
        // However it goes away: another page, a chapter opened over it.
        .onDisappear {
            model.stay?.hideLeaving()
            if host.reading === model { host.reading = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.read")
    }

    private static let coverHeight: CGFloat = 210

    private static func sheetSize(in page: CGSize) -> CGSize {
        CGSize(width: min(1320, max(720, page.width - 40)), height: min(900, max(460, page.height - 48)))
    }

    // MARK: Top

    private var cover: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: model.title)
                .font(PaperType.hero)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("friends.read.title")
            if let page = model.page {
                Text(verbatim: FriendWords.range(page))
                    .font(.callout.monospacedDigit())
                    .accessibilityIdentifier("friends.read.range")
            }
        }
        .foregroundStyle(.white)
        .shadow(color: Paper.shadow.opacity(0.45), radius: 3, y: 1)
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: Self.coverHeight, alignment: .bottomLeading)
        .background {
            ZStack {
                Paper.well
                if let photo = model.page == nil ? model.card.cover : model.page?.cover {
                    FriendReadingPicture(model: model, photo: photo, tellsFailure: false)
                        .id(photo)
                }
                LinearGradient(
                    stops: [.init(color: .clear, location: 0.35), .init(color: Paper.shadow.opacity(0.6), location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .accessibilityHidden(true)
        }
        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
    }

    private func noteCard(_ note: FriendReadingModel.Note) -> some View {
        let words = FriendWords.note(note, mayWrite: model.writing?.mayWrite == true)
        return FriendShelfNote(symbol: words.symbol, title: words.title, detail: words.detail) {
            if note.canRetry {
                FriendShelfAction(String(localized: "Try again", table: "Friends"), id: "friends.read.retry") { await model.refresh() }
            }
        }
        .transition(.opacity)
        .accessibilityIdentifier("friends.read.note")
    }

    /// Photos that somebody was sending when it was interrupted. Nothing goes
    /// on by itself.
    private func photoNotice(_ notice: FriendWritingModel.PhotoNotice) -> some View {
        let words = FriendWords.notice(notice)
        return FriendShelfNote(symbol: "clock", title: words.title, detail: words.detail) {
            if notice.state == .unanswered {
                FriendShelfAction(FriendWords.check, id: "friends.interrupted.check") { await model.writing?.check() }
            } else {
                FriendShelfAction(String(localized: "Hide this", table: "Friends"), id: "friends.interrupted.hide") { model.writing?.hidePhotoNotice() }
            }
        }
        .accessibilityIdentifier("friends.interrupted")
    }

    // MARK: Days

    /// Built only as they come by: a chapter may hold many photos.
    private func days(_ page: FriendChapterPage) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 230, maximum: 420), spacing: 20, alignment: .top)], alignment: .leading, spacing: 20
        ) {
            ForEach(page.days) { (day: FriendChapterPage.Day) in
                Section {
                    ForEach(day.photos) { (photo: FriendChapterPage.Photo) in block(photo) }
                } header: {
                    heading(day)
                }
            }
        }
    }

    private func heading(_ day: FriendChapterPage.Day) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: FriendWords.day(day))
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)
            if day.count > 0 {
                Text(verbatim: FriendWords.photos(day.count))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(Paper.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.top, 14)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("friends.read.day")
    }

    private func block(_ photo: FriendChapterPage.Photo) -> some View {
        let caption: String = FriendWords.caption(photo)
        return VStack(alignment: .leading, spacing: 8) {
            if photo.look == .removed, let id = photo.photo, let areThere = model.writing?.removedMeanwhile(id) {
                FriendShelfNote(
                    symbol: "info.circle", title: String(localized: "The photo was removed while you were writing", table: "Friends"),
                    detail: areThere ? String(localized: "Your words are here with the others.", table: "Friends") : nil
                ) {}
                    .accessibilityIdentifier("friends.read.removedMeanwhile")
            }
            tile(photo, caption: caption)
            if !caption.isEmpty {
                Text(verbatim: caption)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    // The photo itself says it to VoiceOver.
                    .accessibilityHidden(true)
            }
            ForEach(photo.words) { (words: FriendChapterPage.Words) in wordsRow(words) }
            if let id = photo.photo { unsent(at: id) }
        }
    }

    @ViewBuilder
    private func tile(_ photo: FriendChapterPage.Photo, caption: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
        if photo.look == .picture, let id = photo.photo {
            Button { opened = FriendOpenedPhoto(id: photo.id) } label: {
                FriendReadingPicture(model: model, photo: id)
                    .aspectRatio(3 / 2, contentMode: .fit)
                    .clipShape(shape)
                    .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: caption.isEmpty ? String(localized: "Photo") : caption))
            .accessibilityIdentifier("friends.read.photo")
        } else {
            FriendGapTile(look: photo.look, ratio: 3 / 2, radius: PaperRadius.control)
        }
    }

    private func wordsRow(_ words: FriendChapterPage.Words) -> some View {
        FriendWordsRow(
            words: words, faceSide: 28, nameFont: .caption,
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
            FriendUnsentRow(words: words, writing: writing, faceSide: 28, nameFont: .caption)
        }
    }

    private var writeAboutChapter: some View {
        Button { model.writing?.write(at: nil) } label: {
            Label(FriendWords.writeMore, systemImage: "pencil")
        }
        .accessibilityIdentifier("friends.write.chapter")
    }

    private var addPhotos: some View {
        Button { wantsPhotos = true } label: {
            Label(FriendWords.addPhotos, systemImage: "plus")
        }
        .disabled(model.writing?.mayAddPhotos != true)
        .accessibilityIdentifier("friends.add")
    }

    private var bring: some View {
        Button { wantsToBring = true } label: {
            Label(FriendWords.bring, systemImage: "book.closed")
        }
        .disabled(model.writing?.mayAddPhotos != true)
        .accessibilityIdentifier("friends.bring")
    }
}
