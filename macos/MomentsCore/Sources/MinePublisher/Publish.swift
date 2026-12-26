// high-risk: the only place that decides what another person gets
import MineStore

/// One copy in somebody's outbox, field by field. A kind or field that is not
/// written here cannot leave.
public enum Shown: Codable, Hashable, Sendable {
    case chapter(id: MineID, name: String?)
    case photo(id: MineID, chapter: MineID, place: String?)

    public var id: MineID {
        switch self {
        case .chapter(let id, _), .photo(let id, _, _): id
        }
    }
}

/// Everything this connection may have, worked out from Mine alone.
public func publish(_ mine: Mine, to connection: MineID) -> [MineID: Shown] {
    guard mine.connection(connection) != nil else { return [:] }
    var shown: [MineID: Shown] = [:]
    for record in mine.records.values {
        switch record {
        case .chapter(let chapter) where goes(chapter: chapter.id, mine, connection):
            shown[chapter.id] = .chapter(id: chapter.id, name: chapter.name)
        case .photo(let photo) where goes(photo: photo.id, mine, connection):
            guard let filing = mine.filing(photo.id) else { continue }
            shown[photo.id] = .photo(id: photo.id, chapter: filing.chapter, place: photo.place)
        case .chapter, .photo, .filing, .pass, .grant, .closing, .connection:
            continue
        }
    }
    return shown
}

private func goes(chapter: MineID, _ mine: Mine, _ connection: MineID) -> Bool {
    mine.chapter(chapter) != nil && mine.grant(chapter, connection) != nil
}

private func goes(photo: MineID, _ mine: Mine, _ connection: MineID) -> Bool {
    guard mine.photo(photo) != nil, let filing = mine.filing(photo),
          let pass = mine.pass(photo), pass.chapter == filing.chapter, mine.chapter(filing.chapter) != nil,
          let grant = mine.grant(filing.chapter, connection) else { return false }
    // What the machine opened goes only to somebody whose share page showed it.
    return pass.byHand || grant.sights.contains { $0.covers(pass) }
}
