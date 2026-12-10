import Foundation

/// Works out each Library section's memories once, for the page that builds
/// the sections, instead of a query and a pass over the section's photos in
/// every section's body.
enum LibrarySectionMemories {
    /// Each section's memories, in `memories` order: a trip memory for a
    /// "trip:<id>" section, and day or photo memories for the days its
    /// photos were taken. Same rule as `LibrarySectionView.sectionMemories` had.
    /// The day keys come ready-made from the page (`cachedSectionDayKeys`).
    ///
    /// Indexes `memories` once in O(memories) instead of scanning every
    /// SwiftData memory model for every section (O(sections × memories)).
    static func make(
        sections: [LibrarySection],
        dayKeysBySection: [String: Set<String>],
        memories: [CollectionMemory]
    ) -> [String: [CollectionMemory]] {
        guard !memories.isEmpty, !sections.isEmpty else { return [:] }
        var tripMemories: [String: [(order: Int, memory: CollectionMemory)]] = [:]
        var dayMemories: [String: [(order: Int, memory: CollectionMemory)]] = [:]
        for (order, memory) in memories.enumerated() {
            switch memory.scope {
            case .trip:
                tripMemories[memory.scopeKey, default: []].append((order, memory))
            case .day, .photo:
                dayMemories[memory.scopeKey, default: []].append((order, memory))
            }
        }
        var result: [String: [CollectionMemory]] = [:]
        result.reserveCapacity(sections.count)
        for section in sections {
            var matched: [(order: Int, memory: CollectionMemory)] = []
            if section.id.hasPrefix("trip:") {
                let tripID = String(section.id.dropFirst("trip:".count))
                if let entries = tripMemories[tripID] {
                    matched.append(contentsOf: entries)
                }
            }
            if !dayMemories.isEmpty, let dayKeys = dayKeysBySection[section.id], !dayKeys.isEmpty {
                for key in dayKeys {
                    if let entries = dayMemories[key] {
                        matched.append(contentsOf: entries)
                    }
                }
            }
            guard !matched.isEmpty else { continue }
            if matched.count > 1 {
                matched.sort { (lhs: (order: Int, memory: CollectionMemory), rhs: (order: Int, memory: CollectionMemory)) -> Bool in
                    lhs.order < rhs.order
                }
            }
            result[section.id] = matched.map(\.memory)
        }
        return result
    }

    /// Whether two maps hold the same memory ids, in the same order, for every
    /// section. The page assigns a freshly matched map only when this is false:
    /// a section list rebuilt with unchanged memories must not redraw every
    /// section. Only the ids are compared, because a memory's text is read from
    /// the same model object either way.
    static func sameIDs(
        _ current: [String: [CollectionMemory]],
        _ next: [String: [CollectionMemory]]
    ) -> Bool {
        guard current.count == next.count else { return false }
        for (sectionID, left) in current {
            guard let right = next[sectionID], left.count == right.count else { return false }
            for index in left.indices where left[index].id != right[index].id {
                return false
            }
        }
        return true
    }
}
