// high-risk: sharing: when everything shared was read, which decides whether something is really gone
import Foundation

/// Per engine, when this launch first heard that each of its shared spaces
/// (the shared zone, every circle) was read to the end. A later read can
/// break off half way, so only the first one counts.
public struct WholeReadDates<Engine: Hashable, Space: Hashable> {
    private struct Reads {
        /// When the engine first told which spaces it has.
        var heard: Date
        var wanted: Set<Space> = []
        var dates: [Space: Date] = [:]
    }

    private var engines: [Engine: Reads] = [:]

    public init() {}

    /// `read` are the spaces read since launch; one that is no longer among
    /// them (the engine started over) loses its date.
    public mutating func note(_ engine: Engine, wanted: Set<Space>, read: Set<Space>, now: Date = Date()) {
        var reads: Reads = engines[engine] ?? Reads(heard: now)
        reads.wanted = wanted
        reads.dates = Dictionary(uniqueKeysWithValues: read.map { ($0, reads.dates[$0] ?? now) })
        engines[engine] = reads
    }

    /// Engines that are gone.
    public mutating func keep(_ running: Set<Engine>) {
        engines = engines.filter { running.contains($0.key) }
    }

    /// The date up to which nothing shared can be missing here; nil while a
    /// space is not read or an engine was not heard from. An engine without
    /// shared spaces has nothing to read.
    public func readAt(running: [Engine]) -> Date? {
        var first: Date?
        for engine in running {
            guard let reads = engines[engine] else { return nil }
            var dates: [Date] = [reads.heard]
            if !reads.wanted.isEmpty {
                dates = reads.wanted.compactMap { reads.dates[$0] }
                guard dates.count == reads.wanted.count else { return nil }
            }
            for date in dates { first = min(first ?? date, date) }
        }
        return first
    }
}
