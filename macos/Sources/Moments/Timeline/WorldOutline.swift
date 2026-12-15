import CoreGraphics
import Foundation

/// Country outlines for the little route maps on trip cards: Natural Earth's
/// 1:50m admin-0 boundaries (public domain, via the world-atlas package),
/// simplified to about 0.03° and stored as rings of 1/90° steps. Loaded
/// once from the app bundle; nothing is fetched from the network.
///
/// File: "MWL1", ring count (UInt32), then per ring a point count (UInt32)
/// and that many (longitude, latitude) Int16 pairs, little-endian.
struct WorldOutline: Sendable {
    struct Ring: Sendable {
        /// Longitude, latitude in degrees.
        let points: [SIMD2<Double>]
        let minLongitude: Double
        let maxLongitude: Double
        let minLatitude: Double
        let maxLatitude: Double
    }

    let rings: [Ring]

    static let shared: WorldOutline = {
        guard let url = Bundle.main.url(forResource: "WorldOutline", withExtension: "bin"),
              let data = try? Data(contentsOf: url) else { return WorldOutline(rings: []) }
        return WorldOutline(data: data) ?? WorldOutline(rings: [])
    }()

    /// Decodes the bundled outline off the main thread during app startup so
    /// the first photo viewer or chapter map never blocks Frame 0 on disk I/O.
    static func prewarm() {
        Task.detached(priority: .utility) {
            _ = Self.shared
        }
    }

    init(rings: [Ring]) {
        self.rings = rings
    }

    init?(data: Data) {
        let parsed: [Ring]? = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.count >= 8,
                  bytes[0] == 0x4D, bytes[1] == 0x57, bytes[2] == 0x4C, bytes[3] == 0x31 else {
                return nil
            }
            @inline(__always)
            func uint32(_ at: Int) -> Int {
                Int(bytes[at]) | Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) << 16 | Int(bytes[at + 3]) << 24
            }
            @inline(__always)
            func int16(_ at: Int) -> Double {
                Double(Int16(bitPattern: UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8)) / 90
            }
            let count = uint32(4)
            var offset = 8
            var rings: [Ring] = []
            rings.reserveCapacity(count)
            for _ in 0..<count {
                guard offset + 4 <= bytes.count else { return nil }
                let pointCount = uint32(offset)
                offset += 4
                guard offset + pointCount * 4 <= bytes.count else { return nil }
                var points: [SIMD2<Double>] = []
                points.reserveCapacity(pointCount)
                var prevLon: Double = 0
                for index in 0..<pointCount {
                    var lon = int16(offset + index * 4)
                    let lat = int16(offset + index * 4 + 2)
                    if index > 0 {
                        // Rings that cross the 180° meridian (Russia's far east, Fiji)
                        // jump from +180 to -180; unwrap them so they stay one shape.
                        let step = lon - prevLon
                        if step > 180 { lon -= 360 } else if step < -180 { lon += 360 }
                    }
                    prevLon = lon
                    points.append(SIMD2(lon, lat))
                }
                offset += pointCount * 4
                let ring = Self.ring(points)
                rings.append(ring)
                if ring.maxLongitude > 180 {
                    rings.append(Self.ring(points.map { SIMD2($0.x - 360, $0.y) }))
                } else if ring.minLongitude < -180 {
                    rings.append(Self.ring(points.map { SIMD2($0.x + 360, $0.y) }))
                }
            }
            return rings
        }
        guard let parsed else { return nil }
        self.rings = parsed
    }

    private static func ring(_ points: [SIMD2<Double>]) -> Ring {
        guard let first = points.first else {
            return Ring(points: points, minLongitude: 0, maxLongitude: 0, minLatitude: 0, maxLatitude: 0)
        }
        var minLon = first.x
        var maxLon = first.x
        var minLat = first.y
        var maxLat = first.y
        for point in points.dropFirst() {
            if point.x < minLon { minLon = point.x }
            if point.x > maxLon { maxLon = point.x }
            if point.y < minLat { minLat = point.y }
            if point.y > maxLat { maxLat = point.y }
        }
        return Ring(
            points: points,
            minLongitude: minLon,
            maxLongitude: maxLon,
            minLatitude: minLat,
            maxLatitude: maxLat
        )
    }

    /// Rings that reach into the given box of longitudes and latitudes.
    func rings(longitudes: ClosedRange<Double>, latitudes: ClosedRange<Double>) -> [Ring] {
        rings.filter {
            $0.maxLongitude >= longitudes.lowerBound && $0.minLongitude <= longitudes.upperBound
                && $0.maxLatitude >= latitudes.lowerBound && $0.minLatitude <= latitudes.upperBound
        }
    }
}
