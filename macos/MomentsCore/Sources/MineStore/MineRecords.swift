// high-risk: everything a person makes, writes, shows and takes back

/// Random, or made repeatably from an older ID; never a name or a path.
public typealias MineID = String

/// The act that wrote a record, and the state of Mine it was written in.
public struct Stamp: Codable, Hashable, Sendable {
    public var device: MineID
    public var number: Int
    public var state: Int
}

public struct Photo: Codable, Hashable, Sendable {
    public var id: MineID
    public var place: String?

    public init(id: MineID, place: String? = nil) {
        self.id = id
        self.place = place
    }
}

public struct Chapter: Codable, Hashable, Sendable {
    public var id: MineID
    /// Typed by hand. A name the app makes up would tell of hidden photos.
    public var name: String?

    public init(id: MineID, name: String? = nil) {
        self.id = id
        self.name = name
    }
}

/// Where a photo lies. It says nothing about who sees it.
public struct Filing: Codable, Hashable, Sendable {
    public var photo: MineID
    public var chapter: MineID
    public var byHand: Bool
    /// The machine put it into a chapter somebody sees; a hand has to say yes.
    public var waiting: Bool
}

/// "This photo goes along with its chapter." Without one, only its maker sees it.
public struct Pass: Codable, Hashable, Sendable {
    public var thing: MineID
    /// The chapter it was shown in.
    public var chapter: MineID
    public var byHand: Bool
    public var stamp: Stamp
}

/// What the person had before their eyes when they shared.
public struct Sight: Codable, Hashable, Sendable {
    /// The newest confirmed state of Mine on that page.
    public var state: Int
    public var device: MineID
    public var number: Int

    /// Whether the page showed what this machine pass opened.
    public func covers(_ pass: Pass) -> Bool {
        pass.stamp.state <= state
            || (pass.stamp.device == device && pass.stamp.number < number)
    }
}

/// "This connection may have this chapter."
public struct Grant: Codable, Hashable, Sendable {
    public var chapter: MineID
    public var connection: MineID
    public var sights: [Sight]
}

/// What a closing took, so that undo gives back exactly that.
public enum Taken: Codable, Hashable, Sendable {
    case nothing
    case waiting
    case pass(Pass)
    case grant(Grant)
}

/// A hand took something back. Never dropped.
public struct Closing: Codable, Hashable, Sendable {
    public var id: MineID
    public var target: Target
    public var taken: Taken

    public enum Target: Codable, Hashable, Sendable {
        /// The photo itself, in whatever chapter it lies.
        case thing(MineID)
        case grant(chapter: MineID, connection: MineID)
    }
}

/// One person's account behind one link. A new link is a new connection.
public struct Connection: Codable, Hashable, Sendable {
    public var id: MineID

    public init(id: MineID) { self.id = id }
}

public enum MineRecord: Codable, Hashable, Sendable {
    case photo(Photo)
    case chapter(Chapter)
    case filing(Filing)
    case pass(Pass)
    case grant(Grant)
    case closing(Closing)
    case connection(Connection)

    public var key: MineKey {
        switch self {
        case .photo(let photo): .photo(photo.id)
        case .chapter(let chapter): .chapter(chapter.id)
        case .filing(let filing): .filing(filing.photo)
        case .pass(let pass): .pass(pass.thing)
        case .grant(let grant): .grant(chapter: grant.chapter, connection: grant.connection)
        case .closing(let closing): .closing(closing.id)
        case .connection(let connection): .connection(connection.id)
        }
    }
}

public enum MineKey: Codable, Hashable, Sendable {
    case photo(MineID), chapter(MineID), filing(MineID)
    case pass(MineID), grant(chapter: MineID, connection: MineID)
    case closing(MineID), connection(MineID)
}

/// Everything of one person: one record per key, and the number of its state.
public struct Mine: Codable, Hashable, Sendable {
    public private(set) var records: [MineKey: MineRecord] = [:]
    private var closings: [Closing.Target: Set<MineID>] = [:]
    public var state = 0

    public init() {}

    public mutating func set(_ record: MineRecord) {
        records[record.key] = record
        if case .closing(let closing) = record {
            closings[closing.target, default: []].insert(closing.id)
        }
    }

    public mutating func remove(_ key: MineKey) {
        if case .closing(let closing)? = records[key] {
            closings[closing.target]?.remove(closing.id)
        }
        records[key] = nil
    }

    public func closings(of target: Closing.Target) -> Set<MineID> { closings[target] ?? [] }

    public func photo(_ id: MineID) -> Photo? { if case .photo(let photo)? = records[.photo(id)] { photo } else { nil } }
    public func chapter(_ id: MineID) -> Chapter? {
        if case .chapter(let chapter)? = records[.chapter(id)] { chapter } else { nil }
    }
    public func filing(_ photo: MineID) -> Filing? {
        if case .filing(let filing)? = records[.filing(photo)] { filing } else { nil }
    }
    public func pass(_ thing: MineID) -> Pass? { if case .pass(let pass)? = records[.pass(thing)] { pass } else { nil } }
    public func grant(_ chapter: MineID, _ connection: MineID) -> Grant? {
        if case .grant(let grant)? = records[.grant(chapter: chapter, connection: connection)] { grant } else { nil }
    }
    public func connection(_ id: MineID) -> Connection? {
        if case .connection(let connection)? = records[.connection(id)] { connection } else { nil }
    }
    public func grants(of chapter: MineID) -> [Grant] {
        records.values.compactMap { record in
            if case .grant(let grant) = record, grant.chapter == chapter { grant } else { nil }
        }
    }

}
