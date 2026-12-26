// high-risk: what a person did, kept until iCloud has it

/// One thing a hand or the machine did, written down once and replayed on the
/// newest state of Mine. It says what was before the person's eyes; the replay
/// decides what still holds.
public struct Act: Codable, Hashable, Sendable {
    public var device: MineID
    public var number: Int
    public var kind: Kind

    public init(device: MineID, number: Int, kind: Kind) {
        self.device = device
        self.number = number
        self.kind = kind
    }

    /// `saw` names the closings the person knew of. An opening is carried out
    /// only if Mine holds no other one for the same thing.
    public enum Kind: Codable, Hashable, Sendable {
        case add(Chapter)
        /// The importer found a photo and files it for the first time.
        case found(Photo, chapter: MineID)
        /// `saw` is nil when the page said "only you": it stays that way.
        case file(photo: MineID, into: MineID, saw: Set<MineID>?)
        case show(photo: MineID, in: MineID, saw: Set<MineID>)
        case takeBack(Closing)
        /// Undo of a closing.
        case giveBack(Closing, saw: Set<MineID>)
        case connect(Connection)
        case share(chapter: MineID, connection: MineID, saw: Set<MineID>, state: Int)
    }
}

/// What a page may ask for. Each reads the state the person is looking at.
extension Mine {
    /// A hand took this photo back, and no hand opened it since.
    public func isClosed(_ thing: MineID) -> Bool {
        pass(thing) == nil && filing(thing)?.waiting != true && !closings(of: .thing(thing)).isEmpty
    }

    public func filing(_ photo: MineID, into chapter: MineID) -> Act.Kind {
        .file(photo: photo, into: chapter,
              saw: isClosed(photo) ? nil : closings(of: .thing(photo)))
    }

    /// Nil when the photo lies in no chapter.
    public func showing(_ photo: MineID) -> Act.Kind? {
        filing(photo).map { .show(photo: photo, in: $0.chapter, saw: closings(of: .thing(photo))) }
    }

    public func takingBack(_ thing: MineID, closing id: MineID) -> Act.Kind {
        .takeBack(Closing(id: id, target: .thing(thing), taken: taken(thing)))
    }

    public func sharing(_ chapter: MineID, with connection: MineID) -> Act.Kind {
        .share(chapter: chapter, connection: connection,
               saw: closings(of: .grant(chapter: chapter, connection: connection)), state: state)
    }

    public func unsharing(_ chapter: MineID, with connection: MineID, closing id: MineID) -> Act.Kind {
        .takeBack(Closing(id: id, target: .grant(chapter: chapter, connection: connection),
                          taken: grant(chapter, connection).map { .grant($0) } ?? .nothing))
    }

    public func givingBack(_ closing: Closing) -> Act.Kind {
        .giveBack(closing, saw: closings(of: closing.target))
    }

    /// The photos the share page offers to add: never one a hand took back.
    public func offered(in chapter: MineID) -> Set<MineID> {
        let grants = grants(of: chapter)
        return Set(records.values.compactMap { record in
            guard case .filing(let filing) = record, filing.chapter == chapter else { return nil }
            if filing.waiting { return filing.photo }
            guard let pass = pass(filing.photo), !pass.byHand,
                  grants.contains(where: { grant in !grant.sights.contains { $0.covers(pass) } })
            else { return nil }
            return filing.photo
        })
    }

    private func taken(_ thing: MineID) -> Taken {
        if let pass = pass(thing) { return .pass(pass) }
        return filing(thing)?.waiting == true ? .waiting : .nothing
    }

}
