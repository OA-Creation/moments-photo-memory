import Foundation

/// Countries, towns and time zones from data the app ships, for the places
/// Apple's geocoder cannot name: open water off a coast, a Mac offline. No
/// request leaves the device. Built by `scripts/build_offline_places.py` from
/// Natural Earth (public domain) and timezone-boundary-builder (ODbL); the
/// sources and their licences are in `OfflinePlaces-LICENSE.txt` beside the
/// data in the app.
///
/// Area files ("MOA1"): the area count (UInt32, little-endian), then per
/// area its name (varint length and UTF-8), its ring count (varint) and per
/// ring its point count (varint) and each point as the zigzag varint step
/// from the point before, latitude then longitude, in 1/10000 degrees (the
/// first from 0, 0). A point is inside an area when an odd number of the
/// area's rings surround it, so holes need no flag.
public struct OfflineAreaMap: Sendable {
    struct Ring: Sendable {
        let area: Int
        /// Latitude, longitude pairs in 1/10000 degrees.
        let points: [Int32]
        let minLatitude: Int32
        let maxLatitude: Int32
        let minLongitude: Int32
        let maxLongitude: Int32

        var boxArea: Int64 {
            Int64(maxLatitude - minLatitude) * Int64(maxLongitude - minLongitude)
        }
    }

    public let names: [String]
    private let rings: [Ring]

    public init?(data: Data) {
        var reader = OfflineDataReader(data)
        // Every count is checked against the bytes left (an area or ring takes
        // at least one byte, a point two) and every step against the size of
        // the globe, so damaged data is refused instead of trapping.
        guard reader.take(magic: "MOA1"), let count = reader.uint32(), count <= reader.remaining else { return nil }
        var names: [String] = []
        var rings: [Ring] = []
        for area in 0..<count {
            guard let name = reader.text(), let ringCount = reader.varint(), ringCount >= 0, ringCount <= reader.remaining else { return nil }
            names.append(name)
            for _ in 0..<ringCount {
                guard let pointCount = reader.varint(), pointCount >= 0, pointCount <= reader.remaining / 2 else { return nil }
                var points: [Int32] = []
                points.reserveCapacity(pointCount * 2)
                var latitude: Int = 0
                var longitude: Int = 0
                var minLatitude: Int32 = .max, maxLatitude: Int32 = .min
                var minLongitude: Int32 = .max, maxLongitude: Int32 = .min
                for _ in 0..<pointCount {
                    guard let dLatitude = reader.zigzag(), let dLongitude = reader.zigzag(),
                          OfflineDataReader.isStep(dLatitude), OfflineDataReader.isStep(dLongitude) else { return nil }
                    latitude += dLatitude
                    longitude += dLongitude
                    guard OfflineDataReader.isStep(latitude), OfflineDataReader.isStep(longitude) else { return nil }
                    let lat: Int32 = Int32(latitude)
                    let lon: Int32 = Int32(longitude)
                    points.append(lat)
                    points.append(lon)
                    minLatitude = min(minLatitude, lat)
                    maxLatitude = max(maxLatitude, lat)
                    minLongitude = min(minLongitude, lon)
                    maxLongitude = max(maxLongitude, lon)
                }
                guard pointCount >= 3 else { continue }
                rings.append(Ring(
                    area: Int(area),
                    points: points,
                    minLatitude: minLatitude,
                    maxLatitude: maxLatitude,
                    minLongitude: minLongitude,
                    maxLongitude: maxLongitude
                ))
            }
        }
        guard reader.isAtEnd else { return nil }
        self.names = names
        self.rings = rings
    }

    /// The area around a point. Where two simplified outlines overlap along
    /// a border, the one with the smaller surrounding ring wins.
    public func area(at point: GeoPoint) -> String? {
        let latitude: Double = point.latitude * OfflineDataReader.stepsPerDegree
        let longitude: Double = point.longitude * OfflineDataReader.stepsPerDegree
        var parity: [Int: Bool] = [:]
        var smallest: [Int: Int64] = [:]
        for ring in rings {
            guard Double(ring.minLatitude) <= latitude, latitude <= Double(ring.maxLatitude),
                  Double(ring.minLongitude) <= longitude, longitude <= Double(ring.maxLongitude),
                  Self.surrounds(ring.points, latitude: latitude, longitude: longitude) else { continue }
            parity[ring.area, default: false].toggle()
            smallest[ring.area] = min(smallest[ring.area] ?? .max, ring.boxArea)
        }
        let inside: [Int] = parity.filter { (_, odd: Bool) in odd }.map(\.key)
        let best: Int? = inside.min { (lhs: Int, rhs: Int) in
            let left: Int64 = smallest[lhs] ?? .max
            let right: Int64 = smallest[rhs] ?? .max
            return left != right ? left < right : names[lhs] < names[rhs]
        }
        return best.map { (index: Int) in names[index] }
    }

    /// Even-odd ray casting along the latitude.
    private static func surrounds(_ points: [Int32], latitude: Double, longitude: Double) -> Bool {
        let count: Int = points.count / 2
        var inside: Bool = false
        var previous: Int = count - 1
        for current in 0..<count {
            let currentLatitude = Double(points[current * 2])
            let currentLongitude = Double(points[current * 2 + 1])
            let previousLatitude = Double(points[previous * 2])
            let previousLongitude = Double(points[previous * 2 + 1])
            if (currentLatitude > latitude) != (previousLatitude > latitude) {
                let crossing: Double = (previousLongitude - currentLongitude) * (latitude - currentLatitude)
                    / (previousLatitude - currentLatitude) + currentLongitude
                if longitude < crossing { inside.toggle() }
            }
            previous = current
        }
        return inside
    }
}

/// Towns and cities with their names in English, Chinese and German, for
/// "near Kyoto" when nothing better is known. Town files ("MOT1"): the count
/// (UInt32, little-endian), then per town its latitude and longitude as
/// zigzag varints in 1/10000 degrees, its ISO 3166-1 country code (two ASCII
/// bytes) and its English, Chinese and German names (varint length and UTF-8
/// each).
public struct OfflineTowns: Sendable {
    public struct Town: Equatable, Sendable {
        public let point: GeoPoint
        public let countryCode: String
        public let englishName: String
        public let chineseName: String
        public let germanName: String

        /// The name for a language code such as "zh-Hans", "de" or "en";
        /// English for any other language.
        public func name(forLanguage language: String) -> String {
            if language.hasPrefix("zh") { return chineseName }
            if language.hasPrefix("de") { return germanName }
            return englishName
        }
    }

    public let towns: [Town]
    private let index: NearestPlaceIndex

    public init?(data: Data) {
        var reader = OfflineDataReader(data)
        // A town takes at least nine bytes.
        guard reader.take(magic: "MOT1"), let count = reader.uint32(), count <= reader.remaining / 9 else { return nil }
        var towns: [Town] = []
        towns.reserveCapacity(count)
        for _ in 0..<count {
            guard let latitude = reader.zigzag(), let longitude = reader.zigzag(),
                  OfflineDataReader.isStep(latitude, degrees: 90), OfflineDataReader.isStep(longitude, degrees: 180),
                  let code = reader.ascii(count: 2),
                  let english = reader.text(), let chinese = reader.text(), let german = reader.text() else { return nil }
            towns.append(Town(
                point: GeoPoint(
                    latitude: Double(latitude) / OfflineDataReader.stepsPerDegree,
                    longitude: Double(longitude) / OfflineDataReader.stepsPerDegree
                ),
                countryCode: code,
                englishName: english,
                chineseName: chinese,
                germanName: german
            ))
        }
        guard reader.isAtEnd else { return nil }
        self.towns = towns
        self.index = NearestPlaceIndex(entries: towns.enumerated().map { (offset: Int, town: Town) in
            NearestPlaceIndex.Entry(point: town.point, name: String(offset))
        })
    }

    /// The nearest town at most `meters` away, and how far it is.
    public func nearest(to point: GeoPoint, within meters: Double) -> (town: Town, meters: Double)? {
        guard let found = index.nearestName(to: point, within: meters), let offset = Int(found) else { return nil }
        let town: Town = towns[offset]
        return (town, point.distance(to: town.point))
    }
}

/// What the shipped data says about a point.
public struct OfflinePlace: Equatable, Sendable {
    /// ISO 3166-1 alpha-2: the country around the point, else the nearby
    /// town's.
    public let countryCode: String?
    /// The nearest town within `OfflinePlaces.nearbyMeters`.
    public let town: OfflineTowns.Town?

    /// Both nil: the data was asked and knows nothing there.
    public init(countryCode: String?, town: OfflineTowns.Town?) {
        self.countryCode = countryCode
        self.town = town
    }
}

/// The three files together.
public struct OfflinePlaces: Sendable {
    /// How far a town may be and still be the one a place is "near".
    public static let nearbyMeters: Double = 50_000

    public let countries: OfflineAreaMap
    public let towns: OfflineTowns
    public let timeZones: OfflineAreaMap

    public init(countries: OfflineAreaMap, towns: OfflineTowns, timeZones: OfflineAreaMap) {
        self.countries = countries
        self.towns = towns
        self.timeZones = timeZones
    }

    /// Reads `OfflineCountries.bin`, `OfflineTowns.bin` and
    /// `OfflineTimeZones.bin` from a folder.
    public init?(folder: URL) {
        guard let countries = (try? Data(contentsOf: folder.appending(path: "OfflineCountries.bin"))).flatMap(OfflineAreaMap.init(data:)),
              let towns = (try? Data(contentsOf: folder.appending(path: "OfflineTowns.bin"))).flatMap(OfflineTowns.init(data:)),
              let timeZones = (try? Data(contentsOf: folder.appending(path: "OfflineTimeZones.bin"))).flatMap(OfflineAreaMap.init(data:)) else {
            return nil
        }
        self.init(countries: countries, towns: towns, timeZones: timeZones)
    }

    /// The country and nearby town of a point. Off a coast, outside every
    /// outline, the country is the nearby town's.
    public func place(at point: GeoPoint) -> OfflinePlace? {
        let town: OfflineTowns.Town? = towns.nearest(to: point, within: Self.nearbyMeters)?.town
        let country: String? = countries.area(at: point) ?? town?.countryCode
        guard country != nil || town != nil else { return nil }
        return OfflinePlace(countryCode: country, town: town)
    }

    /// One place from several points, such as a place's photos nearest its
    /// centre first (`PlaceProbes`): the first point near a town, else the
    /// first inside a country.
    public func place(atAny points: [GeoPoint]) -> OfflinePlace? {
        var countryOnly: OfflinePlace?
        for point in points {
            guard let place = place(at: point) else { continue }
            if place.town != nil { return place }
            if countryOnly == nil { countryOnly = place }
        }
        return countryOnly
    }

    /// Trilingual (English, Simplified Chinese, German) country names for an
    /// ISO 3166-1 alpha-2 code, used for offline geographic search hierarchy.
    public static func countryNames(for countryCode: String) -> [String] {
        let code = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.count == 2 else { return [] }
        var names: [String] = []
        if let builtin = builtInCountryNames[code] {
            names.append(contentsOf: builtin)
        }
        for localeID in ["en", "zh-Hans", "de"] {
            if let localized = Locale(identifier: localeID).localizedString(forRegionCode: code),
               !localized.isEmpty,
               localized.uppercased() != code {
                names.append(localized)
            }
        }
        var seen: Set<String> = []
        return names.filter { name in
            let key = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            return !key.isEmpty && seen.insert(key).inserted
        }
    }

    /// Deduplicated trilingual town + country names at `point` from the
    /// bundled offline dataset (zero network calls).
    public func searchNames(at point: GeoPoint) -> [String] {
        guard let resolved = place(at: point) else { return [] }
        var names: [String] = []
        if let town = resolved.town {
            names.append(town.englishName)
            names.append(town.chineseName)
            names.append(town.germanName)
        }
        if let code = resolved.countryCode {
            names.append(contentsOf: Self.countryNames(for: code))
        }
        var seen: Set<String> = []
        return names.filter { name in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            return seen.insert(key).inserted
        }
    }

    private static let builtInCountryNames: [String: [String]] = [
        "AE": ["United Arab Emirates", "阿联酋", "Vereinigte Arabische Emirate"],
        "AT": ["Austria", "奥地利", "Österreich"],
        "AU": ["Australia", "澳大利亚", "Australien"],
        "BE": ["Belgium", "比利时", "Belgien"],
        "BR": ["Brazil", "巴西", "Brasilien"],
        "CA": ["Canada", "加拿大", "Kanada"],
        "CH": ["Switzerland", "瑞士", "Schweiz"],
        "CN": ["China", "中国", "China"],
        "CZ": ["Czechia", "捷克", "Tschechien"],
        "DE": ["Germany", "德国", "Deutschland"],
        "DK": ["Denmark", "丹麦", "Dänemark"],
        "EG": ["Egypt", "埃及", "Ägypten"],
        "ES": ["Spain", "西班牙", "Spanien"],
        "FI": ["Finland", "芬兰", "Finnland"],
        "FR": ["France", "法国", "Frankreich"],
        "GB": ["United Kingdom", "英国", "Vereinigtes Königreich"],
        "GR": ["Greece", "希腊", "Griechenland"],
        "HK": ["Hong Kong", "香港", "中国香港", "Hongkong"],
        "HR": ["Croatia", "克罗地亚", "Kroatien"],
        "HU": ["Hungary", "匈牙利", "Ungarn"],
        "ID": ["Indonesia", "印度尼西亚", "Indonesien"],
        "IE": ["Ireland", "爱尔兰", "Irland"],
        "IN": ["India", "印度", "Indien"],
        "IS": ["Iceland", "冰岛", "Island"],
        "IT": ["Italy", "意大利", "Italien"],
        "JP": ["Japan", "日本", "Japan"],
        "KR": ["South Korea", "韩国", "Südkorea"],
        "MA": ["Morocco", "摩洛哥", "Marokko"],
        "MO": ["Macao", "澳门", "中国澳门", "Macau"],
        "MX": ["Mexico", "墨西哥", "Mexiko"],
        "MY": ["Malaysia", "马来西亚", "Malaysia"],
        "NL": ["Netherlands", "荷兰", "Niederlande"],
        "NO": ["Norway", "挪威", "Norwegen"],
        "NZ": ["New Zealand", "新西兰", "Neuseeland"],
        "PH": ["Philippines", "菲律宾", "Philippinen"],
        "PL": ["Poland", "波兰", "Polen"],
        "PT": ["Portugal", "葡萄牙", "Portugal"],
        "QA": ["Qatar", "卡塔尔", "Katar"],
        "RU": ["Russia", "俄罗斯", "Russland"],
        "SE": ["Sweden", "瑞典", "Schweden"],
        "SG": ["Singapore", "新加坡", "Singapur"],
        "TH": ["Thailand", "泰国", "Thailand"],
        "TN": ["Tunisia", "突尼斯", "Tunesien"],
        "TR": ["Turkey", "土耳其", "Türkei"],
        "TW": ["Taiwan", "台湾", "中国台湾", "Taiwan"],
        "US": ["United States", "美国", "USA", "Vereinigte Staaten"],
        "VN": ["Vietnam", "越南", "Vietnam"],
        "ZA": ["South Africa", "南非", "Südafrika"],
    ]

    /// The tz identifier of the zone around a point, on land or in a
    /// country's waters; nil out at sea (see `NauticalTimeZone`). Zones
    /// that have kept the same clock since 1970 share one identifier
    /// (Réunion's is Asia/Dubai, Svalbard's Europe/Berlin): right for the
    /// time of any photo, not a name to show.
    public func timeZoneIdentifier(at point: GeoPoint) -> String? {
        timeZones.area(at: point)
    }

    /// The zone around a point as this system knows it. A zone newer than
    /// the system's own time zone data is the zone it was split from.
    public func timeZone(at point: GeoPoint) -> TimeZone? {
        timeZoneIdentifier(at: point).flatMap(Self.knownTimeZone(named:))
    }

    /// Zones the shipped data has that older systems don't, and the zone
    /// each was split from (tzdata 2025b).
    static let splitFrom: [String: String] = [
        "America/Coyhaique": "America/Santiago",
    ]

    static func knownTimeZone(named name: String) -> TimeZone? {
        TimeZone(identifier: name) ?? splitFrom[name].flatMap(TimeZone.init(identifier:))
    }
}

/// Reads the varint-packed offline data files.
struct OfflineDataReader {
    static let stepsPerDegree: Double = 10_000

    private let bytes: [UInt8]
    private var offset: Int = 0

    init(_ data: Data) {
        self.bytes = [UInt8](data)
    }

    var isAtEnd: Bool { offset == bytes.count }

    var remaining: Int { bytes.count - offset }

    /// At most `degrees` either way, in steps; by default a full turn of
    /// the globe, which no outline jumps further than.
    static func isStep(_ value: Int, degrees: Int = 360) -> Bool {
        let limit: Int = degrees * Int(stepsPerDegree)
        return value >= -limit && value <= limit
    }

    mutating func take(magic: String) -> Bool {
        let expected: [UInt8] = Array(magic.utf8)
        guard offset + expected.count <= bytes.count, Array(bytes[offset..<(offset + expected.count)]) == expected else { return false }
        offset += expected.count
        return true
    }

    mutating func uint32() -> Int? {
        guard offset + 4 <= bytes.count else { return nil }
        let value: Int = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
        offset += 4
        return value
    }

    mutating func varint() -> Int? {
        var value: Int = 0
        var shift: Int = 0
        while offset < bytes.count, shift < 63 {
            let byte: UInt8 = bytes[offset]
            offset += 1
            value |= Int(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }

    mutating func zigzag() -> Int? {
        guard let raw = varint() else { return nil }
        return (raw >> 1) ^ -(raw & 1)
    }

    mutating func text() -> String? {
        guard let length = varint(), length >= 0, length <= remaining else { return nil }
        let value: String? = String(bytes: bytes[offset..<(offset + length)], encoding: .utf8)
        offset += length
        return value
    }

    mutating func ascii(count: Int) -> String? {
        guard count <= remaining else { return nil }
        let value: String? = String(bytes: bytes[offset..<(offset + count)], encoding: .ascii)
        offset += count
        return value
    }
}
