import Foundation

/// Names the places on the map's visited lists with a reverse geocoder that
/// limits how often an app may ask. Apple's allows about 50 requests a minute
/// (no published figure), and a refusal looks just like a network failure.
///
/// Each place is asked at its probe points in turn (`PlaceProbes`) until one
/// names it. A probe the geocoder knows nothing about moves on to the next;
/// a place no probe names is reported as nothing found, which the caller
/// remembers for a while, not for ever. A failed request ends the run
/// when the Mac is offline. Online, it is taken for the rate limit: the run
/// waits and asks the same probe again, until `maximumFailuresInARow`
/// requests have failed one after another and the geocoder looks down.
public struct VisitedPlaceNaming<Name> {
    /// One place to name and the points to ask at, best first.
    public struct Place: Equatable {
        public let id: String
        public let probes: [GeoPoint]

        public init(id: String, probes: [GeoPoint]) {
            self.id = id
            self.probes = probes
        }
    }

    /// What one request answered.
    public enum Answer {
        case named(Name)
        /// The geocoder answered and knows nothing here: open water, or land
        /// it has no name for.
        case nothingHere
    }

    /// What became of one place.
    public enum Outcome {
        /// Named by the answer at `probe`.
        case named(Name, probe: GeoPoint)
        /// Every probe was answered with nothing.
        case nothingFound
    }

    /// Why a run stopped.
    public enum Ending: Equatable {
        case finished
        /// A request failed while macOS said the Mac was offline.
        case offline
        /// `maximumFailuresInARow` requests failed one after another while
        /// the Mac was online: longer than waiting for the rate limit.
        case gaveUp
        case cancelled
    }

    /// Sends one request: an answer, or a thrown error when the request failed.
    public var ask: (GeoPoint) async throws -> Answer
    /// Returns when the next request may go out (the app-wide pace).
    public var pace: () async -> Void
    /// Whether macOS says the Mac is online.
    public var isOnline: () async -> Bool
    /// Waits before the same probe is asked again after a failure; false
    /// when the wait was cancelled.
    public var waitAfterFailure: () async -> Bool
    /// Failed requests in a row, online, that end the run (`.gaveUp`). Any
    /// answer starts the count again.
    public var maximumFailuresInARow: Int

    public init(
        ask: @escaping (GeoPoint) async throws -> Answer,
        pace: @escaping () async -> Void,
        isOnline: @escaping () async -> Bool,
        waitAfterFailure: @escaping () async -> Bool,
        maximumFailuresInARow: Int = 5
    ) {
        self.ask = ask
        self.pace = pace
        self.isOnline = isOnline
        self.waitAfterFailure = waitAfterFailure
        self.maximumFailuresInARow = max(1, maximumFailuresInARow)
    }

    /// Names the places in order and hands each outcome to `report` as it
    /// arrives, so a long run fills the lists as it goes.
    public func run(_ places: [Place], report: (Place, Outcome) async -> Void) async -> Ending {
        var failuresInARow: Int = 0
        for place in places {
            if Task.isCancelled { return .cancelled }
            var outcome: Outcome = .nothingFound
            probing: for probe in place.probes {
                while true {
                    await pace()
                    if Task.isCancelled { return .cancelled }
                    do {
                        let answer: Answer = try await ask(probe)
                        failuresInARow = 0
                        switch answer {
                        case .named(let name):
                            outcome = .named(name, probe: probe)
                            break probing
                        case .nothingHere:
                            continue probing
                        }
                    } catch is CancellationError {
                        return .cancelled
                    } catch {
                        if Task.isCancelled { return .cancelled }
                        guard await isOnline() else { return .offline }
                        failuresInARow += 1
                        guard failuresInARow < maximumFailuresInARow else { return .gaveUp }
                        guard await waitAfterFailure() else { return .cancelled }
                    }
                }
            }
            await report(place, outcome)
        }
        return .finished
    }
}
