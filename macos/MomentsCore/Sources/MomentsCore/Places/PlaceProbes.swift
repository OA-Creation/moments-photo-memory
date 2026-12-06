import Foundation

/// Where to ask a reverse geocoder about a group of photos: at the photos
/// themselves, never at their average. The average of a coastal city's
/// photos often lies in its bay, where the geocoder knows no country; a
/// photo was taken where someone stood.
///
/// The photo nearest the group's centre comes first. After it come the next
/// nearest that are at least `separationMeters` from every point already
/// chosen, so asking again never asks about the same spot.
public enum PlaceProbes {
    public static let separationMeters: Double = 1_000

    /// Up to `limit` points to ask at, best first. Without photos the centre
    /// itself is the only point.
    public static func points(center: GeoPoint?, photos: [GeoPoint], limit: Int = 3) -> [GeoPoint] {
        guard limit > 0 else { return [] }
        guard let reference: GeoPoint = center ?? photos.first else { return [] }
        guard !photos.isEmpty else { return [reference] }
        let ordered: [(point: GeoPoint, distance: Double)] = photos
            .map { (point: GeoPoint) in (point: point, distance: point.distance(to: reference)) }
            .sorted { (lhs, rhs) in
                if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
                if lhs.point.latitude != rhs.point.latitude { return lhs.point.latitude < rhs.point.latitude }
                return lhs.point.longitude < rhs.point.longitude
            }
        var chosen: [GeoPoint] = []
        for candidate in ordered {
            let isApart: Bool = chosen.allSatisfy { (point: GeoPoint) in
                !(point.distance(to: candidate.point) < separationMeters)
            }
            guard isApart else { continue }
            chosen.append(candidate.point)
            if chosen.count == limit { break }
        }
        return chosen
    }
}
