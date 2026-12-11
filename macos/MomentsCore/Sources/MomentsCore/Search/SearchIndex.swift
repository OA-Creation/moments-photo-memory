import Foundation

/// The search index the Library keeps: every photo's texts and compact
/// metadata, folded into small corpora of `chunkSize` photos each, so a change
/// to a few photos folds only the chunks they are in instead of the whole
/// library.
public struct SearchIndex: Sendable {
    /// How many photos one chunk holds at most.
    public let chunkSize: Int
    /// Each photo's texts as given.
    private var texts: [String: [String]] = [:]
    /// Each photo's compact metadata (day key, flags, exact tokens).
    private var metas: [String: SearchPhotoMeta] = [:]
    /// The chunk each photo is in.
    private var chunkOf: [String: Int] = [:]
    /// The photos of each chunk.
    private var members: [[String]] = []
    /// Each chunk, folded.
    private var corpora: [SearchCorpus] = []

    public init(chunkSize: Int = 256) {
        self.chunkSize = max(1, chunkSize)
    }

    public init(textsByID: [String: [String]], chunkSize: Int = 256) {
        self.init(chunkSize: chunkSize)
        update(textsByID.mapValues { Optional($0) })
    }

    public init(
        textsByID: [String: [String]],
        metaByID: [String: SearchPhotoMeta],
        chunkSize: Int = 256
    ) {
        self.init(chunkSize: chunkSize)
        var changes: [String: (texts: [String], meta: SearchPhotoMeta)?] = [:]
        changes.reserveCapacity(textsByID.count)
        for (id, value) in textsByID {
            changes[id] = (value, metaByID[id] ?? .empty)
        }
        updateWithMeta(changes)
    }

    /// How many photos the index holds.
    public var count: Int { texts.count }

    /// How many chunks the index is split into.
    public var chunkCount: Int { corpora.count }

    public func contains(_ id: String) -> Bool { texts[id] != nil }

    public func texts(of id: String) -> [String]? { texts[id] }

    public func meta(of id: String) -> SearchPhotoMeta? { metas[id] }

    /// The chunk a photo is in; nil when the index does not hold it.
    public func chunk(of id: String) -> Int? { chunkOf[id] }

    /// `chunk(of:)` for every photo the index holds, shared rather than copied.
    public var chunksByID: [String: Int] { chunkOf }

    /// Every photo the index holds.
    public var ids: Dictionary<String, [String]>.Keys { texts.keys }

    /// Sets each photo's texts; nil takes the photo out. A photo whose texts
    /// are unchanged costs nothing. Only the chunks that changed are folded
    /// again. Returns how many photos changed.
    @discardableResult
    public mutating func update(_ changes: [String: [String]?]) -> Int {
        var wrapped: [String: (texts: [String], meta: SearchPhotoMeta)?] = [:]
        wrapped.reserveCapacity(changes.count)
        for (id, value) in changes {
            if let value {
                wrapped[id] = (value, metas[id] ?? .empty)
            } else {
                wrapped[id] = .some(nil)
            }
        }
        return updateWithMeta(wrapped)
    }

    /// Sets each photo's texts and metadata; nil takes the photo out. A photo
    /// whose texts and metadata are both unchanged costs nothing.
    @discardableResult
    public mutating func updateWithMeta(_ changes: [String: (texts: [String], meta: SearchPhotoMeta)?]) -> Int {
        var dirty = Set<Int>()
        var added: [String] = []
        var changed = 0
        for (id, value) in changes {
            if let value {
                if let oldTexts = texts[id] {
                    let oldMeta = metas[id] ?? .empty
                    guard oldTexts != value.texts || oldMeta != value.meta else { continue }
                    texts[id] = value.texts
                    if value.meta == .empty {
                        metas.removeValue(forKey: id)
                    } else {
                        metas[id] = value.meta
                    }
                    if let chunk = chunkOf[id] { dirty.insert(chunk) }
                } else {
                    texts[id] = value.texts
                    if value.meta != .empty { metas[id] = value.meta }
                    added.append(id)
                }
                changed += 1
            } else {
                guard texts.removeValue(forKey: id) != nil else { continue }
                metas.removeValue(forKey: id)
                if let chunk = chunkOf.removeValue(forKey: id) {
                    if let index = members[chunk].firstIndex(of: id) {
                        members[chunk].swapAt(index, members[chunk].count - 1)
                        members[chunk].removeLast()
                    }
                    dirty.insert(chunk)
                }
                changed += 1
            }
        }
        // Sorted, so the same photos always land in the same chunks.
        added.sort()
        for id in added {
            if members.last.map({ $0.count >= chunkSize }) ?? true {
                members.append([])
                corpora.append(SearchCorpus(textsByID: [:]))
            }
            let chunk = members.count - 1
            members[chunk].append(id)
            chunkOf[id] = chunk
            dirty.insert(chunk)
        }
        for chunk in dirty {
            var chunkTexts: [String: [String]] = [:]
            var chunkMetas: [String: SearchPhotoMeta] = [:]
            chunkTexts.reserveCapacity(members[chunk].count)
            for id in members[chunk] {
                chunkTexts[id] = texts[id] ?? []
                if let meta = metas[id] { chunkMetas[id] = meta }
            }
            corpora[chunk] = SearchCorpus(textsByID: chunkTexts, metaByID: chunkMetas)
        }
        return changed
    }

    /// The photos matching `query`; nil when the query has no words.
    public func ids(matching query: String) -> Set<String>? {
        ids(matching: query, referenceDay: nil)
    }

    public func ids(matching query: String, referenceDay: NaturalSearchQueryParser.CalendarDay?) -> Set<String>? {
        let parsed = NaturalSearchQueryParser.parse(query, referenceDay: referenceDay)
        guard !parsed.isEmpty else { return nil }
        var result = Set<String>()
        for corpus in corpora where corpus.count > 0 {
            result.formUnion(corpus.ids(matchingParsed: parsed))
        }
        return result
    }

    /// Multi-signal relevance scores for every photo matching `query`; nil when
    /// the query has no substantive words or filters.
    public func scoredIDs(
        matching query: String,
        referenceDay: NaturalSearchQueryParser.CalendarDay? = nil
    ) -> [String: Int]? {
        let parsed = NaturalSearchQueryParser.parse(query, referenceDay: referenceDay)
        guard !parsed.isEmpty else { return nil }
        var scores: [String: Int] = [:]
        for corpus in corpora where corpus.count > 0 {
            let chunkScores = corpus.scoredIDs(matchingParsed: parsed)
            if !chunkScores.isEmpty {
                scores.merge(chunkScores) { current, incoming in max(current, incoming) }
            }
        }
        return scores
    }
}
