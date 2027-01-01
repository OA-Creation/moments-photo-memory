// high-risk: sharing: what the page of a chapter with friends shows on both devices
import CoreGraphics
import Foundation
import MomentsCore
import SwiftUI

/// On the page of one chapter: reads it for whoever is signed in, and again
/// when the app comes to the front. Put it on a view that stays when the
/// account changes: `follow` closes the page then. Each app itself tells the
/// host when the page has arrived (`page(_:isNow: .open)`).
struct FriendReadingFollowing: ViewModifier {
    let model: FriendReadingModel?
    private let host = FriendChaptersHost.shared
    @Environment(\.scenePhase) private var scenePhase

    init(model: FriendReadingModel?) { self.model = model }

    func body(content: Content) -> some View {
        content
            .task(id: host.accountID) {
                host.follow()
                async let people: Void? = model?.loadPeople()
                await model?.refresh()
                await people
            }
            .onChange(of: scenePhase) { (_: ScenePhase, now: ScenePhase) in
                guard now == .active, let model, !model.isReading else { return }
                Task { await model.refresh() }
                Task { await model.loadPeople() }
            }
            .onChange(of: model?.isGone == true, initial: true) { (_: Bool, isGone: Bool) in
                if isGone, let model { host.chapterClosed(model) }
            }
            .onDisappear { if let model { host.page(model, isNow: .gone) } }
    }
}

extension View {
    /// On the Chapters page, once a chapter closed under its reader.
    func friendChapterClosedAlert() -> some View { modifier(FriendChapterClosedAlert()) }

    /// The note above the photos comes and goes only while the top of the
    /// page is on screen: further down it would move what is being read.
    func friendNote(of model: FriendReadingModel, isAtTop: Bool, shown: Binding<FriendReadingModel.Note?>) -> some View {
        modifier(FriendNoteAtTop(model: model, isAtTop: isAtTop, shown: shown))
    }
}

private struct FriendChapterClosedAlert: ViewModifier {
    @Bindable private var host = FriendChaptersHost.shared

    func body(content: Content) -> some View {
        let title: String = host.closedTitle ?? ""
        let isShown = Binding<Bool>(get: { host.closedTitle != nil }, set: { (shown: Bool) in if !shown { host.closedTitle = nil } })
        content.alert(Text("“\(title)” can’t be opened anymore", tableName: "Friends"), isPresented: isShown) {
            Button(String(localized: "Show what I wrote", table: "Friends")) { host.openMyWords() }
            Button("OK") { host.closedTitle = nil }
        } message: {
            Text("Sharing may have stopped, or you are no longer in this chapter. What you wrote on this device is still here.", tableName: "Friends")
        }
    }
}

private struct FriendNoteAtTop: ViewModifier {
    let model: FriendReadingModel
    let isAtTop: Bool
    @Binding var shown: FriendReadingModel.Note?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Now: Equatable {
        let note: FriendReadingModel.Note?
        let isAtTop: Bool
    }

    func body(content: Content) -> some View {
        content.onChange(of: Now(note: model.note, isAtTop: isAtTop), initial: true) { (_: Now, now: Now) in
            guard now.isAtTop, shown != now.note else { return }
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) { shown = now.note }
        }
    }
}

extension FriendReadingModel.Note {
    /// Seen before and offline: p36 has no button. Opening the page again, or
    /// coming back to the app, reads again.
    var canRetry: Bool {
        if case .offlineSince = self { return false }
        return self != .newerVersion
    }
}

extension FriendWords {
    static func inGMT(_ style: Date.FormatStyle) -> Date.FormatStyle {
        var style = style
        style.timeZone = FriendChapterPage.calendar.timeZone
        return style
    }

    /// "14:20 · added by Jonas". Empty if neither is known.
    static func caption(_ photo: FriendChapterPage.Photo) -> String {
        guard let addedBy = photo.addedBy else { return "" }
        var parts: [String] = []
        if let taken = photo.taken { parts.append(taken.formatted(inGMT(.dateTime.hour().minute()))) }
        switch addedBy {
        case .me: parts.append(String(localized: "added by me", table: "Friends"))
        case .named(let name): parts.append(String(localized: "added by \(name)", table: "Friends"))
        case .unknown: break
        }
        return parts.joined(separator: " · ")
    }

    static var isChinese: Bool { Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true }

    /// "Sunday, Nov 29"
    static func day(_ day: FriendChapterPage.Day) -> String {
        guard let date = day.date else { return String(localized: "Without a date") }
        return date.formatted(inGMT(.dateTime.month(.abbreviated).day().weekday(isChinese ? .abbreviated : .wide)))
    }

    static func photos(_ count: Int) -> String { String(localized: "\(count) photos", table: "Friends") }

    /// "Nov 27 – Dec 1 · 5 days · 16 photos". The year only if it isn't this one.
    static func range(_ page: FriendChapterPage, now: Date = FriendWords.now) -> String {
        var parts: [String] = []
        if let days = page.range { parts = [self.days(days, now: now), String(localized: "\(days.count) days")] }
        if page.photoCount > 0 { parts.append(photos(page.photoCount)) }
        return parts.joined(separator: " · ")
    }

    /// "Nov 27 – Dec 1"
    static func days(_ days: ChapterDays, now: Date = FriendWords.now) -> String {
        let years: [Int] = [days.first, days.last].map { (date: Date) -> Int in FriendChapterPage.calendar.component(.year, from: date) }
        let isThisYear: Bool = years.allSatisfy { $0 == Calendar(identifier: .gregorian).component(.year, from: now) }
        let style: Date.FormatStyle = isThisYear ? .dateTime.month(.abbreviated).day() : .dateTime.year().month(.abbreviated).day()
        let first: String = days.first.formatted(inGMT(style)), last: String = days.last.formatted(inGMT(style))
        return first == last ? first : first + " – " + last
    }

    /// Nil if iCloud doesn't say who.
    static func starter(_ page: FriendChapterPage) -> String? {
        switch page.starter {
        case .me: String(localized: "Started by me", table: "Friends")
        case .named(let name): String(localized: "Started by \(name)", table: "Friends")
        case .unknown: nil
        }
    }

    static func name(_ writer: FriendChapterPage.Writer) -> String? {
        switch writer {
        case .me: String(localized: "Me")
        case .named(let name): name
        case .unknown: nil
        }
    }

    static func note(_ note: FriendReadingModel.Note, mayWrite: Bool = false) -> (symbol: String, title: String, detail: String?) {
        let missing = String(localized: "Not everything loaded. Some may be missing.", table: "Friends")
        switch note {
        case .missing: return ("info.circle", missing, nil)
        case .newerVersion: return ("info.circle", String(localized: "Update Moments to keep syncing"), nil)
        case .offlineSince(let date):
            let detail: String? = mayWrite
                ? String(localized: "You can write now and add it by hand once you’re online.", table: "Friends") : nil
            guard Calendar.current.isDateInToday(date) else {
                let day: String = date.formatted(.dateTime.month(.abbreviated).day())
                return ("clock", String(localized: "Offline. This is how it looked on \(day)", table: "Friends"), detail)
            }
            let time: String = date.formatted(date: .omitted, time: .shortened)
            return ("clock", String(localized: "Offline. This is how it looked today at \(time)", table: "Friends"), detail)
        case .offline: return ("info.circle", String(localized: "No connection"), missing)
        }
    }
}

/// The photo that is open. Its name tells when it was taken: never log it.
struct FriendOpenedPhoto: Identifiable, Equatable {
    let id: String
}

/// The decoded pictures of the open page, in memory only.
@MainActor
final class FriendReadingImages {
    static let shared = FriendReadingImages()

    private final class Decoded {
        let image: CGImage
        /// The size asked for; a small picture may be smaller.
        let side: Int

        init(_ image: CGImage, side: Int) {
            self.image = image
            self.side = side
        }
    }

    private let cache: NSCache<NSString, Decoded> = {
        let cache = NSCache<NSString, Decoded>()
        cache.totalCostLimit = 128 * 1024 * 1024
        return cache
    }()

    /// The largest one decoded so far.
    func image(of photo: FriendPhotoID) -> CGImage? { cache.object(forKey: photo.name as NSString)?.image }

    /// It is decoded, large enough for `side` pixels.
    func has(_ photo: FriendPhotoID, side: Int) -> Bool { (cache.object(forKey: photo.name as NSString)?.side ?? 0) >= side }

    /// With another page or account.
    func clear() { cache.removeAllObjects() }

    /// - Parameter side: the longer side it is shown at, in pixels.
    func load(_ photo: FriendPhotoID, for model: FriendReadingModel, side: Int) async -> CGImage? {
        guard let file = await model.picture(of: photo), !Task.isCancelled else { return nil }
        let decoded: CGImage? = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            ImageDecoding.thumbnail(at: file, maxPixelSize: side)
        }.value
        guard !Task.isCancelled, !model.isForgotten else { return nil }
        guard let decoded else {
            // A damaged copy: the next try loads it again.
            try? FileManager.default.removeItem(at: file)
            model.cannotDecode(photo)
            return nil
        }
        if !has(photo, side: side) {
            cache.setObject(Decoded(decoded, side: side), forKey: photo.name as NSString, cost: decoded.bytesPerRow * decoded.height)
        }
        return decoded
    }
}

/// One shared photo, filling the space it is given. Portraits keep their
/// upper part, where the faces are.
struct FriendReadingPicture: View {
    let model: FriendReadingModel
    let photo: FriendPhotoID
    /// Not on a cover: the photo's own place says it.
    var tellsFailure = true
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: CGImage?
    @State private var size: CGSize = .zero

    /// Tried again after a read that found it, and for a much larger space.
    private struct Attempt: Hashable {
        let photo: FriendPhotoID
        let side: Int
        let attempt: Int
    }

    var body: some View {
        let shown: CGImage? = image ?? FriendReadingImages.shared.image(of: photo)
        Paper.well
            .overlay(alignment: .topLeading) {
                if let shown, size.width > 0 {
                    let drawn: CoverCrop.Rect = Self.frame(of: shown, in: size)
                    Image(decorative: shown, scale: 1)
                        .resizable()
                        .frame(width: CGFloat(drawn.width), height: CGFloat(drawn.height))
                        .offset(x: CGFloat(drawn.x), y: CGFloat(drawn.y))
                        // What is cut off would still take the clicks of
                        // whatever lies there.
                        .allowsHitTesting(false)
                        .transition(.opacity)
                } else if tellsFailure, model.isFailed(photo) {
                    FriendPhotoGap(look: .notLoaded)
                }
            }
            .clipped()
            .onGeometryChange(for: CGSize.self) { (proxy: GeometryProxy) -> CGSize in
                proxy.size
            } action: { (new: CGSize) in
                size = new
            }
            .task(id: Attempt(photo: photo, side: side, attempt: model.attempt)) {
                guard side > 0 else { return }
                if FriendReadingImages.shared.has(photo, side: side) {
                    image = FriendReadingImages.shared.image(of: photo)
                    return
                }
                guard let loaded = await FriendReadingImages.shared.load(photo, for: model, side: side) else { return }
                withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) { image = loaded }
            }
            // Only what is near the screen is held; the cache has its limit.
            .onDisappear { image = nil }
    }

    /// In steps, so that a window that is being resized doesn't decode each
    /// photo again for every point. A 3:4 portrait still fills the width.
    private var side: Int {
        guard size.width > 0, size.height > 0 else { return 0 }
        let longer: CGFloat = max(size.width * 4 / 3, size.height)
        return Int((longer * displayScale / 256).rounded(.up)) * 256
    }

    private static func frame(of image: CGImage, in size: CGSize) -> CoverCrop.Rect {
        let isPortrait: Bool = Double(image.height) > Double(image.width) * 1.05
        return CoverCrop.drawnRect(
            imageSize: CoverCrop.Size(width: Double(image.width), height: Double(image.height)),
            boxSize: CoverCrop.Size(width: Double(size.width), height: Double(size.height)),
            focus: CoverFocus(x: 0.5, y: isPortrait ? 0.3 : 0.5)
        )
    }
}

/// Where a photo would be: taken out, not loaded, or from a newer Moments.
struct FriendPhotoGap: View {
    let look: FriendChapterPage.Photo.Look

    var body: some View {
        Label {
            Text(verbatim: words)
                .multilineTextAlignment(.leading)
        } icon: {
            Image(systemName: "photo")
        }
        .font(.callout)
        .foregroundStyle(Paper.muted)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Paper.well)
    }

    private var words: String {
        switch look {
        case .removed: String(localized: "Photo removed", table: "Friends")
        case .newerVersion: String(localized: "Update Moments to keep syncing")
        case .notLoaded, .picture: String(localized: "This photo can’t be loaded now", table: "Friends")
        }
    }
}

/// The place of a photo that can't be shown, as large as the photo would be;
/// one that was taken out is lower.
struct FriendGapTile: View {
    let look: FriendChapterPage.Photo.Look
    /// Nil if the words need whatever height they take.
    let ratio: CGFloat?
    let radius: CGFloat

    var body: some View {
        Group {
            if look != .removed, let ratio {
                FriendPhotoGap(look: look)
                    .aspectRatio(ratio, contentMode: .fit)
            } else {
                FriendPhotoGap(look: look)
                    .frame(minHeight: 92)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(look == .removed ? "friends.read.removed" : "friends.read.notLoaded")
    }
}

/// What one person wrote: a small face, the name, the words. A name iCloud
/// doesn't tell leaves a face without a letter and no name.
struct FriendWordsRow: View {
    let words: FriendChapterPage.Words
    let faceSide: CGFloat
    let nameFont: Font
    /// Only for the person's own words.
    var onEdit: (() -> Void)?
    /// Only for somebody else's, on the page of whoever started the chapter.
    var onTakeOut: ((FriendChapterPage.Words) -> Void)?
    @State private var asked: FriendChapterPage.Words?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            row.modifier(FriendTakeOutMenu(isOffered: onTakeOut != nil, ask: { asked = words }))
            if let onEdit { FriendPencil(action: onEdit) }
        }
        .friendTakeOutQuestion($asked) { (chosen: FriendChapterPage.Words) in onTakeOut?(chosen) }
    }

    @ViewBuilder
    private var row: some View {
        let name: String? = FriendWords.name(words.writer)
        let isMe: Bool = words.writer == .me
        HStack(alignment: .top, spacing: 10) {
            FriendFace(person: FriendShelfCard.Person(name: name, isMe: isMe), side: faceSide)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: FriendWords.friend(name))
                    .font(nameFont)
                    .foregroundStyle(isMe ? Paper.accent : Paper.muted)
                Text(verbatim: words.text)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .lineSpacing(4)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: faceSide, alignment: .leading)
        }
        .padding(.leading, 4)
        .padding(.trailing, onEdit == nil ? 4 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("friends.read.words")
    }
}
