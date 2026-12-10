import Foundation

/// Cells per degree in `OfflineZoneCells`: 0.0001°, about 11 metres.
let offlineZoneCellsPerDegree: Double = 10_000

/// What the built-in map (`OfflinePlaces`) says about a place, read once per
/// cell of about 11 metres (0.0001°) rather than once per photo: a burst, or
/// photos taken on one spot, share one read, and a cell this small almost
/// never straddles a zone border. Each cell is read at its centre, so the
/// answer does not depend on which photo came first. `Zone` is whatever the
/// reader gives back (a zone identifier, or that the place is out at sea).
public struct OfflineZoneCells<Zone> {
    private let read: (GeoPoint) -> Zone?
    private var cells: [Int64: Zone?] = [:]

    /// `read` gives the map's answer at a point, nil where it has none.
    public init(read: @escaping (GeoPoint) -> Zone?) {
        self.read = read
    }

    /// How many cells the map was read for.
    public var readCount: Int { cells.count }

    /// The map's answer at the centre of the cell around `point`; nil where
    /// it gives none.
    public mutating func zone(at point: GeoPoint) -> Zone? {
        // `GeoPoint` keeps its values finite and in range: longitudes stay
        // within ±1,800,000 cells, so the key is unique.
        let latitude = Int64((point.latitude * offlineZoneCellsPerDegree).rounded())
        let longitude = Int64((point.longitude * offlineZoneCellsPerDegree).rounded())
        let key: Int64 = latitude * 10_000_000 + longitude
        if let known: Zone? = cells[key] { return known }
        let centre = GeoPoint(
            latitude: Double(latitude) / offlineZoneCellsPerDegree,
            longitude: Double(longitude) / offlineZoneCellsPerDegree
        )
        let found: Zone? = read(centre)
        cells[key] = .some(found)
        return found
    }
}
