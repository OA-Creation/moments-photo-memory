// high-risk: sharing: which words and photos of a person's own chapter go into one with friends, and under which photo
import Foundation

/// What stands on the page while somebody brings words and photos from a
/// chapter of their own, and what they chose there. `FriendBringing` says what
/// may be filled in; whatever the person decided wins, for as long as it can
/// still be done. Nothing here is sent; `FriendBringFlow` does that.
public struct FriendBringChoice: Equatable, Sendable {
    /// Where a photo's words go.
    public enum Target: Hashable, Sendable {
        /// Under one that stands in the chapter already.
        case photo(FriendPhotoID)
        /// At the beginning of the chapter.
        case chapter
        /// The photo isn't there and goes along.
        case new
    }

    public struct Line: Equatable, Sendable, Identifiable {
        public enum State: Equatable, Sendable {
            case free
            /// They stand there. They can't go again.
            case already
            /// They may stand there: only the person can tell.
            case maybe
        }

        public let id: String
        public let text: String
        public fileprivate(set) var state = State.free
        public fileprivate(set) var isTicked = false
    }

    /// One photo of the person's chapter, with their words under it.
    public struct Row: Equatable, Sendable, Identifiable {
        /// In the library.
        public let id: String
        /// Nil until the person has said which photo it is.
        public fileprivate(set) var target: Target?
        public fileprivate(set) var lines: [Line]
        /// The photo goes along, if it is `new`.
        public fileprivate(set) var isTicked = false
        /// The person said where its words go.
        public fileprivate(set) var isPut = false
        /// Moments can't tell whether it is there.
        public let isUnsure: Bool
        /// It is this person's own, so it may go along.
        public let mayGoAlong: Bool
        /// Photos of the chapter that it may be, best first.
        public let candidates: [FriendPhotoID]
    }

    /// What goes out in one step.
    public struct Round: Equatable, Sendable {
        public let photos: [String]
        public let words: Set<String>
        public let bytes: Int
    }

    /// What was read for it, all at the same time.
    struct Basis: Equatable, Sendable {
        var offer: FriendChapterWords
        var videos: Set<String>
        var own: [FriendPhotoMatcher.Own]
        var chapter: FriendChapterReading
        var looks: [FriendPhotoID: FriendPhotoMatcher.Look]
    }

    /// In the order of the person's chapter.
    public private(set) var rows: [Row] = []
    /// About the chapter and its days.
    public private(set) var chapterLines: [Line] = []
    /// Photos that couldn't be loaded when they were prepared last.
    public private(set) var failed: Set<String> = []

    private var basis: Basis
    /// What `basis` says is certain.
    private var start: FriendBringing
    // What the person decided.
    private var targets: [String: Target] = [:]
    private var photoTicks: [String: Bool] = [:]
    private var wordTicks: [String: Bool] = [:]
    /// Words that aren't there as the person says, with the entries that made
    /// them look so. Any other one is another question.
    private var notThere: [String: Set<String>] = [:]
    /// Photos that went in from here.
    private var sent: [String: FriendPhotoID] = [:]

    /// Nil if the chapter has to be read again first.
    init?(_ basis: Basis) {
        guard let start = Self.start(basis, sent: [:]) else { return nil }
        self.basis = basis
        self.start = start
        guard work() else { return nil }
    }

    /// The same page after everything was read again. Nil as above.
    func on(_ basis: Basis) -> FriendBringChoice? {
        guard let start = Self.start(basis, sent: sent) else { return nil }
        var next = self
        next.basis = basis
        next.start = start
        return next.work() ? next : nil
    }

    var offer: FriendChapterWords { basis.offer }
    /// There is nothing on the page.
    var hasNothing: Bool { rows.isEmpty && chapterLines.isEmpty }

    private static func start(_ basis: Basis, sent: [String: FriendPhotoID]) -> FriendBringing? {
        FriendBringing(offer: basis.offer, own: basis.own, chapter: basis.chapter, looks: basis.looks, sent: sent)
    }

    /// The photos of the chapter, for whoever looks for the right one.
    public func photos(for id: String) -> [FriendPhotoID] {
        let first = rows.first { $0.id == id }?.candidates ?? []
        return first + basis.chapter.photos.map(\.id).filter { !first.contains($0) }
    }

    public func time(of id: String) -> FriendPhotoTime? { basis.own.first { $0.libraryID == id }?.time }

    // MARK: What the person decides

    /// Its words go there, and so does the photo if it is `new`: that is what
    /// they want now, whatever was ticked before.
    mutating func put(_ id: String, _ target: Target) {
        guard let row = rows.first(where: { $0.id == id }), row.target != target else { return }
        switch target {
        case .new: guard row.mayGoAlong else { return }
        case .photo(let photo): guard isLive(photo) else { return }
        case .chapter: guard !row.lines.isEmpty else { return }
        }
        targets[id] = target
        photoTicks[id] = nil
        for line in row.lines { wordTicks[line.id] = nil }
        _ = work()
    }

    mutating func toggle(photo id: String) {
        guard let row = rows.first(where: { $0.id == id }), row.target == .new else { return }
        photoTicks[id] = !row.isTicked
        _ = work()
    }

    /// - Parameter isNotThere: the person was asked and says so.
    mutating func toggle(word id: String, isNotThere: Bool = false) {
        guard let line = lines.first(where: { $0.id == id }), line.state != .already else { return }
        guard !line.isTicked else {
            wordTicks[id] = false
            _ = work()
            return
        }
        if let row = rows.first(where: { $0.lines.contains { $0.id == id } }) {
            guard let target = row.target, target != .new || row.isTicked else { return }
        }
        if line.state == .maybe {
            guard isNotThere else { return }
            notThere[id] = entries(saying: line.text)
        }
        // The same words at the same place go once: the ones ticked last.
        let step = step()
        for other in lines where other.isTicked && !step.repeated([id, other.id]).isEmpty { wordTicks[other.id] = false }
        wordTicks[id] = true
        _ = work()
    }

    // MARK: What goes

    private var lines: [Line] { rows.flatMap(\.lines) + chapterLines }

    public var chosenPhotos: [String] { rows.filter { $0.target == .new && $0.isTicked }.map(\.id) }
    public var chosenWords: Set<String> { Set(lines.filter(\.isTicked).map(\.id)) }
    public var isEmpty: Bool { chosenPhotos.isEmpty && chosenWords.isEmpty }

    /// Whether the same would go to the same places, and as much is known of
    /// whether the photos are there.
    func sends(sameAs other: FriendBringChoice) -> Bool {
        chosenPhotos == other.chosenPhotos && chosenWords == other.chosenWords
            && chosenPhotos.allSatisfy { start.newPhotos.contains($0) == other.start.newPhotos.contains($0) && start.asks[$0] == other.start.asks[$0] }
            && places.filter { chosenWords.contains($0.key) } == other.places.filter { chosenWords.contains($0.key) }
            && offer == other.offer
    }

    /// The photos to prepare. What couldn't be loaded is tried after the others.
    var next: [String] {
        let chosen = chosenPhotos
        return Array((chosen.filter { !failed.contains($0) } + chosen.filter(failed.contains)).prefix(FriendPostLimit.measured.photos))
    }

    /// As many of them as one step holds, with their words, after the words
    /// that need no photo. Nil if none can go.
    /// - Parameter sizes: the bytes of each copy; one that is missing couldn't
    ///   be loaded.
    mutating func round(of ids: [String], sizes: [String: Int]) -> Round? {
        failed = failed.intersection(chosenPhotos).subtracting(ids).union(ids.filter { sizes[$0] == nil })
        var room = FriendRoundRoom(bytes: FriendPostLimit.measured.bytes, records: FriendRoundRoom.records)
        let placed = rows.filter { $0.target != .new }.flatMap(\.lines) + chapterLines
        var words = Set(placed.filter(\.isTicked).map(\.id).prefix(room.records))
        room.records -= words.count
        var photos: [String] = [], bytes = 0
        for id in ids {
            guard let size = sizes[id], let row = rows.first(where: { $0.id == id }) else { continue }
            let own = row.lines.filter(\.isTicked).map(\.id)
            guard room.take(bytes: size, records: 1 + own.count) else { break }
            photos.append(id)
            words.formUnion(own)
            bytes += size
        }
        return photos.isEmpty && words.isEmpty ? nil : Round(photos: photos, words: words, bytes: bytes)
    }

    /// Nothing that is ticked is left for another one.
    func isAll(_ round: Round) -> Bool { round.photos.count == chosenPhotos.count && round.words == chosenWords }

    func step(_ round: Round, photos: [FriendStep.Photo]) -> FriendStep {
        FriendStep(photos: photos, offer: offer, ticked: round.words, places: places, notThere: settled)
    }

    /// The round is in the chapter, its photos under these names.
    mutating func landed(_ round: Round, photos: [FriendPhotoID]) {
        for (id, photo) in zip(round.photos, photos) {
            sent[id] = photo
            // That was about this one time.
            targets[id] = nil
            photoTicks[id] = nil
        }
    }

    // MARK: Working it out

    private var places: [String: FriendStep.Place] {
        var places: [String: FriendStep.Place] = [:]
        for row in rows {
            for line in row.lines {
                switch row.target {
                case .photo(let photo): places[line.id] = .photo(photo)
                case .chapter: places[line.id] = .chapter
                case .new, nil: break
                }
            }
        }
        return places
    }

    /// Words that only look as if they were there.
    private var settled: Set<String> {
        let said = lines.filter { line in notThere[line.id].map { entries(saying: line.text).isSubset(of: $0) } ?? false }
        return start.notThere.union(said.map(\.id))
    }

    private func entries(saying text: String) -> Set<String> {
        Set(basis.chapter.entries.filter { $0.writer == basis.chapter.me && $0.text == text }.map(\.name))
    }

    private func isLive(_ photo: FriendPhotoID) -> Bool { basis.chapter.photos.contains { $0.id == photo } }

    /// With every photo that would go along.
    private func step() -> FriendStep {
        let noPicture = SyncAssetRef(sha256: "", byteCount: 0, pixelWidth: 0, pixelHeight: 0)
        let photos = rows.filter { $0.target == .new }.map { (row: Row) -> FriendStep.Photo in
            FriendStep.Photo(libraryID: row.id, time: .undated(added: nil), picture: noPicture)
        }
        return FriendStep(photos: photos, offer: offer, places: places, notThere: settled)
    }

    private mutating func work() -> Bool {
        rows = offer.photos.compactMap { row($0) }
        chapterLines = offer.chapter.map { Line(id: $0.id, text: $0.text) }
        guard let standing = step().standing(in: basis.chapter) else { return false }
        let settled = settled, certain = start.ticked
        /// Words that nobody decided about are ticked if they are certain, or
        /// if the person has just put them there.
        func worked(_ line: Line, isPut: Bool, mayGo: Bool) -> Line {
            var line = line
            if standing.already.contains(line.id) {
                line.state = .already
            } else if standing.maybe.contains(line.id), !settled.contains(line.id) {
                line.state = .maybe
            } else {
                line.isTicked = mayGo && (wordTicks[line.id] ?? (isPut || certain.contains(line.id)))
            }
            return line
        }
        for index in rows.indices {
            let row = rows[index], isPut = targets[row.id] != nil
            let mayGo = row.target == .new ? row.isTicked : row.target != nil
            // With a photo that only the person could tick, so are its words.
            rows[index].lines = row.lines.map { worked($0, isPut: isPut || photoTicks[row.id] == true, mayGo: mayGo) }
        }
        chapterLines = chapterLines.map { worked($0, isPut: false, mayGo: true) }
        let twice = step().repeated(chosenWords)
        for index in rows.indices {
            for line in rows[index].lines.indices where twice.contains(rows[index].lines[line].id) { rows[index].lines[line].isTicked = false }
        }
        for line in chapterLines.indices where twice.contains(chapterLines[line].id) { chapterLines[line].isTicked = false }
        return true
    }

    /// Nil if it has nothing to bring. A video can't go in; what was written
    /// under it can, where the person puts it.
    private mutating func row(_ selection: FriendChapterWords.Selection) -> Row? {
        let id = selection.photo.id, isVideo = basis.videos.contains(id)
        guard selection.photo.recentlyDeleted == false, let isOwn = selection.photo.isOwn else { return nil }
        let isNew = start.newPhotos.contains(id) || start.unsurePhotos.contains(id)
        var isUnsure = false, target: Target?
        let landed = sent[id].flatMap { isLive($0) ? $0 : nil }
        if let landed {
            target = .photo(landed)
        } else if isVideo {
            target = nil
        } else if case .photo(let photo)? = selection.words.first.flatMap({ start.places[$0.id] }) {
            target = .photo(photo)
        } else if isNew {
            target = .new
        } else if start.asks[id] != nil, isOwn, selection.words.isEmpty {
            target = .new
            isUnsure = true
        } else if selection.words.isEmpty {
            return nil
        }
        // Taken out meanwhile: they have to say it again.
        if case .photo(let photo)? = targets[id], !isLive(photo) {
            targets[id] = nil
            for word in selection.words { wordTicks[word.id] = nil }
        }
        // It isn't theirs, as it turned out, or it went in from here.
        let mayGoAlong = isOwn && !isVideo && landed == nil
        if targets[id] == .new, !mayGoAlong { targets[id] = nil }
        if !mayGoAlong { photoTicks[id] = nil }
        target = targets[id] ?? target
        if selection.words.isEmpty, target != .new { return nil }
        var row = Row(
            id: id, target: target, lines: selection.words.map { Line(id: $0.id, text: $0.text) }, isUnsure: isUnsure,
            mayGoAlong: mayGoAlong, candidates: (start.asks[id] ?? []).filter(isLive)
        )
        row.isPut = targets[id] != nil
        row.isTicked = target == .new && (photoTicks[id] ?? (targets[id] == .new || start.newPhotos.contains(id)))
        return row
    }
}
