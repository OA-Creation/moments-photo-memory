import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import MomentsCore
import UniformTypeIdentifiers

enum MediaMetadataReaderError: LocalizedError {
    case unsupported(URL)
    case unreadable(URL)

    var errorDescription: String? {
        switch self {
        case .unsupported(let url): return String(localized: "Unsupported media type.") + " " + url.lastPathComponent
        case .unreadable(let url): return String(localized: "Moments could not read media metadata.") + " " + url.lastPathComponent
        }
    }
}

struct MediaMetadataReader {
    /// Photos up to this size are read once into memory so SHA-256 hashing and
    /// ImageIO metadata/thumbnail decoding share the same bytes without a
    /// second disk read. Larger files (and all videos) stream from disk.
    private static let maxInMemoryPhotoBytes = 32 * 1024 * 1024

    #if os(macOS)
    /// Security-scoped bookmarks succeed only inside an App Sandbox; skipping
    /// the guaranteed-to-fail attempt when unsandboxed avoids an extra system
    /// call per file while preserving security-scoped bookmarks in sandboxed builds.
    private static let isSandboxed: Bool = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    #else
    private static let isSandboxed: Bool = false
    #endif

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    func read(url: URL) async throws -> ImportedMediaMetadata {
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
        let kind = mediaKind(for: url, contentType: nil)
        let bookmark = Self.makeBookmark(for: url)

        switch kind {
        case .photo, .live:
            let hash: String
            let decoded: (properties: [CFString: Any], pixelWidth: Int, pixelHeight: Int, thumbnail: CGImage)
            if let fileSize = values?.fileSize, fileSize > 0, fileSize <= Self.maxInMemoryPhotoBytes {
                let data: Data
                do {
                    data = try Data(contentsOf: url)
                } catch {
                    throw MediaMetadataReaderError.unreadable(url)
                }
                hash = Self.sha256(data: data)
                // Any bytes named .jpg open as an image source. One with no size,
                // truncated container framing, or nothing to draw (not a photo,
                // or damaged), is not imported: Moments could only show a
                // made-up picture for it.
                guard Self.hasCompleteImageContainer(data),
                      let result = ImageDecoding.propertiesAndThumbnail(from: data, maxPixelSize: 64),
                      result.thumbnail.width > 0, result.thumbnail.height > 0 else {
                    throw MediaMetadataReaderError.unreadable(url)
                }
                if data.count < 65_536, ImageDecoding.image(from: data, decodeImmediately: true) == nil {
                    throw MediaMetadataReaderError.unreadable(url)
                }
                decoded = result
            } else {
                hash = try Self.sha256(url: url)
                guard let result = ImageDecoding.propertiesAndThumbnail(at: url, maxPixelSize: 64),
                      result.thumbnail.width > 0, result.thumbnail.height > 0 else {
                    throw MediaMetadataReaderError.unreadable(url)
                }
                decoded = result
            }
            let properties = decoded.properties
            let oriented = Self.orientedDimensions(
                width: decoded.pixelWidth,
                height: decoded.pixelHeight,
                properties: properties
            )
            let pixelWidth = oriented.width
            let pixelHeight = oriented.height
            let perceptualHash = PerceptualHash.dHash(decoded.thumbnail)
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]
            let parsedDate = Self.captureDate(from: exif)
            let captureDate = parsedDate?.date ?? values?.contentModificationDate ?? values?.creationDate ?? .now
            let source: ImportCaptureDateSource = parsedDate == nil ? .fileDateFallback : .exif
            let coordinate = Self.coordinate(from: gps)

            return ImportedMediaMetadata(
                id: hash,
                bookmarkData: bookmark,
                fileName: url.lastPathComponent,
                contentHash: hash,
                captureDate: captureDate,
                captureDateSource: source,
                timeZoneOffsetMinutes: parsedDate?.offsetMinutes,
                latitude: coordinate?.latitude,
                longitude: coordinate?.longitude,
                width: pixelWidth,
                height: pixelHeight,
                kind: kind,
                duration: nil,
                exactCaptureDate: parsedDate?.wallClockDate == nil ? parsedDate?.date : nil,
                dateHintUTC: parsedDate == nil ? captureDate : nil,
                timeConfidence: parsedDate?.wallClockDate == nil
                    ? (parsedDate == nil ? .low : .exact)
                    : .zoneUnknown,
                timeZoneIdentifier: parsedDate?.offsetMinutes.flatMap { TimeZone(secondsFromGMT: $0 * 60)?.identifier },
                parentDirectoryKey: url.deletingLastPathComponent().standardizedFileURL.path,
                appleContentIdentifier: Self.appleContentIdentifier(from: properties),
                wallClockDate: parsedDate?.wallClockDate,
                perceptualHash: perceptualHash
            )
        case .video:
            let hash = try Self.sha256(url: url)
            let asset = AVURLAsset(url: url)
            let durationTime = try? await asset.load(.duration)
            let duration = durationTime?.seconds
            let creationItem = try? await asset.load(.creationDate)
            let assetMetadata = (try? await asset.load(.metadata)) ?? []
            let quickTime = await Self.quickTimeValues(from: assetMetadata, creationItem: creationItem)
            let date = Self.videoCaptureDate(quickTime: quickTime)
            let fileDate = values?.contentModificationDate ?? values?.creationDate ?? .now
            let captureDate = date?.date ?? fileDate
            let wallClockDate = date?.isWallClock == true ? date?.date : nil
            let tracks = try? await asset.load(.tracks)
            let videoTrack = tracks?.first(where: { $0.mediaType == .video })
            let size = videoTrack.map { $0.naturalSize.applying($0.preferredTransform) }
            let width = Int(abs(size?.width ?? 0))
            let height = Int(abs(size?.height ?? 0))
            // No picture in it: not a video, or a damaged one.
            guard width > 0, height > 0 else { throw MediaMetadataReaderError.unreadable(url) }
            let coordinate = quickTime.location.flatMap {
                ImportLocation.usable(latitude: $0.latitude, longitude: $0.longitude)
            }
            return ImportedMediaMetadata(
                id: hash,
                bookmarkData: bookmark,
                fileName: url.lastPathComponent,
                contentHash: hash,
                captureDate: captureDate,
                captureDateSource: date == nil ? .fileDateFallback : .asset,
                timeZoneOffsetMinutes: date?.offsetMinutes,
                latitude: coordinate?.latitude,
                longitude: coordinate?.longitude,
                width: width,
                height: height,
                kind: .video,
                duration: duration,
                exactCaptureDate: date == nil || wallClockDate != nil ? nil : captureDate,
                dateHintUTC: date == nil ? captureDate : nil,
                timeConfidence: date == nil ? .low : (wallClockDate == nil ? .exact : .zoneUnknown),
                timeZoneIdentifier: date?.offsetMinutes.flatMap { TimeZone(secondsFromGMT: $0 * 60)?.identifier },
                parentDirectoryKey: url.deletingLastPathComponent().standardizedFileURL.path,
                appleContentIdentifier: Self.appleContentIdentifier(from: assetMetadata),
                wallClockDate: wallClockDate
            )
        }
    }

    /// The QuickTime values a video's place and time come from, as text.
    struct QuickTimeValues: Equatable {
        /// `com.apple.quicktime.location.ISO6709`, or the user-data and
        /// common location an MP4 may carry instead.
        var location: GeoPoint?
        /// `com.apple.quicktime.creationdate`, which phones write with the
        /// local offset, e.g. `2026-01-01T12:34:56+0200`.
        var creationDate: QuickTimeMetadata.CreationDate?
        /// The asset's own creation date (the movie header's UTC time).
        var assetCreationDate: Date?
    }

    private static func quickTimeValues(from metadata: [AVMetadataItem], creationItem: AVMetadataItem?) async -> QuickTimeValues {
        var values = QuickTimeValues()
        // Phones write the full metadata key; older cameras and MP4 files the
        // user-data or common one. The first readable one wins, in this order.
        let locationIdentifiers: [AVMetadataIdentifier] = [
            .quickTimeMetadataLocationISO6709,
            .quickTimeUserDataLocationISO6709,
            .commonIdentifierLocation
        ]
        for identifier in locationIdentifiers where values.location == nil {
            for item in metadata where item.identifier == identifier {
                if let text = try? await item.load(.stringValue),
                   let point = QuickTimeMetadata.location(iso6709: text) {
                    values.location = point
                    break
                }
            }
        }
        for item in metadata where item.identifier == .quickTimeMetadataCreationDate {
            if let text = try? await item.load(.stringValue),
               let parsed = QuickTimeMetadata.creationDate(text) {
                values.creationDate = parsed
                break
            }
        }
        if let creationItem {
            let text = try? await creationItem.load(.stringValue)
            let parsed = text.flatMap(QuickTimeMetadata.creationDate)
            if values.creationDate == nil { values.creationDate = parsed }
            // A zone-less text's date value was read in this Mac's zone, not
            // the place's, so only a value with a zone (or none) is absolute.
            if parsed?.isWallClock != true {
                values.assetCreationDate = try? await creationItem.load(.dateValue)
            }
        }
        return values
    }

    /// A stated offset or `Z` wins; then the movie header's UTC time; a
    /// zone-less wall-clock value comes last, so the import resolves its zone
    /// from the place the same way it does for offset-less photos.
    static func videoCaptureDate(quickTime: QuickTimeValues) -> QuickTimeMetadata.CreationDate? {
        if let parsed = quickTime.creationDate, !parsed.isWallClock { return parsed }
        if let absolute = quickTime.assetCreationDate {
            return QuickTimeMetadata.CreationDate(date: absolute, offsetMinutes: nil, isWallClock: false)
        }
        return quickTime.creationDate
    }

    /// Swaps raw pixel width and height when EXIF/TIFF orientation indicates a
    /// 90° or 270° rotation (orientations 5 through 8), matching display aspect.
    static func orientedDimensions(width: Int, height: Int, properties: [CFString: Any]) -> (width: Int, height: Int) {
        let orientation: Int? = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue
            ?? ((properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFOrientation] as? NSNumber)?.intValue
        if let orientation, (5...8).contains(orientation) {
            return (height, width)
        }
        return (width, height)
    }

    /// Rejects obviously truncated/corrupt JPEG or PNG files that still carry a
    /// readable header (which ImageIO can otherwise turn into half-decoded gray
    /// frames or empty rows).
    static func hasCompleteImageContainer(_ data: Data) -> Bool {
        guard data.count >= 16 else { return false }
        let bytes = [UInt8](data.prefix(8))
        // JPEG: starts with SOI (FF D8) and must terminate with EOI (FF D9).
        if bytes[0] == 0xFF && bytes[1] == 0xD8 {
            let tailCount = min(data.count, 16)
            let tail = [UInt8](data.suffix(tailCount))
            // Ignore trailing NUL/whitespace padding some cameras append after EOI.
            var end = tail.count - 1
            while end > 0 && (tail[end] == 0x00 || tail[end] == 0x0A || tail[end] == 0x0D) {
                end -= 1
            }
            return end >= 1 && tail[end - 1] == 0xFF && tail[end] == 0xD9
        }
        // PNG: 8-byte signature must end with an IEND chunk (49 45 4E 44).
        if bytes == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
            let tail = data.suffix(min(data.count, 32))
            return tail.range(of: Data([0x49, 0x45, 0x4E, 0x44])) != nil
        }
        return true
    }

    private func mediaKind(for url: URL, contentType: UTType?) -> MediaKind {
        let type = contentType ?? UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true { return .video }
        return .photo
    }

    private static func makeBookmark(for url: URL) -> Data {
        // Sandboxed releases receive a security-scoped bookmark. The regular
        // bookmark fallback keeps synthetic/unit-test folders usable in an
        // unsandboxed test host while preserving the same in-place reference.
        if isSandboxed, let scoped = try? url.bookmarkData(options: OriginalMediaBookmark.securityScopedCreation) {
            return scoped
        }
        if let regular = try? url.bookmarkData() {
            return regular
        }
        // Some unsandboxed command-line test hosts cannot create Cocoa
        // bookmarks. Keep an explicitly tagged runtime-only fallback so
        // the test still verifies in-place access without committing paths.
        return Data(OriginalMediaBookmark.pathFallbackPrefix.utf8) + Data(url.path.utf8)
    }

    static func captureDate(from exif: [CFString: Any]?) -> (date: Date, offsetMinutes: Int?, wallClockDate: Date?)? {
        guard let exif else { return nil }
        let value: String
        let subsecRaw: Any?
        if let original = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            value = original
            subsecRaw = exif[kCGImagePropertyExifSubsecTimeOriginal] ?? exif[kCGImagePropertyExifSubsecTimeDigitized]
        } else if let digitized = exif[kCGImagePropertyExifDateTimeDigitized] as? String {
            value = digitized
            subsecRaw = exif[kCGImagePropertyExifSubsecTimeDigitized] ?? exif[kCGImagePropertyExifSubsecTimeOriginal]
        } else {
            return nil
        }
        guard let baseParsed = parseEXIFUTCDate(value) else { return nil }
        let parsed = baseParsed.addingTimeInterval(parseEXIFSubsecond(subsecRaw))

        let offsetString = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String
            ?? exif[kCGImagePropertyExifOffsetTimeDigitized] as? String
        guard let offsetString, let offsetMinutes = parseOffset(offsetString) else {
            // UTC wall-clock preserves the components without claiming they are UTC.
            return (parsed, nil, parsed)
        }
        // The EXIF wall-clock value is interpreted in the declared offset.
        let utcDate = parsed.addingTimeInterval(TimeInterval(-offsetMinutes * 60))
        return (utcDate, offsetMinutes, nil)
    }

    /// Parses EXIF `SubsecTimeOriginal` / `SubsecTimeDigitized` fractional
    /// second digits (for example `"123"` -> `0.123`, `"05"` -> `0.05`) into
    /// a non-negative `TimeInterval` strictly below `1.0`.
    static func parseEXIFSubsecond(_ raw: Any?) -> TimeInterval {
        if let text = raw as? String {
            var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix(".") { trimmed.removeFirst() }
            let digits = String(trimmed.prefix { $0 >= "0" && $0 <= "9" }.prefix(9))
            guard !digits.isEmpty, let value = Double(digits), value > 0 else { return 0 }
            let fraction = value / pow(10.0, Double(digits.count))
            return (fraction > 0 && fraction < 1) ? fraction : 0
        }
        if let number = raw as? NSNumber {
            let value = number.doubleValue
            if value > 0 && value < 1 { return value }
        }
        return 0
    }

    /// Parses standard EXIF `"yyyy:MM:dd HH:mm:ss"` into a UTC `Date` without
    /// allocating a `DateFormatter` per photo, falling back to `DateFormatter`
    /// only for non-standard formats.
    static func parseEXIFUTCDate(_ value: String) -> Date? {
        if let fast = parseStandardEXIFDate(value) { return fast }
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        dateFormatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return dateFormatter.date(from: value)
    }

    private static func parseStandardEXIFDate(_ value: String) -> Date? {
        let bytes = Array(value.utf8)
        guard bytes.count == 19,
              bytes[4] == 58, bytes[7] == 58, bytes[10] == 32, bytes[13] == 58, bytes[16] == 58,
              let year = parseDigits(bytes, 0, 4),
              let month = parseDigits(bytes, 5, 2),
              let day = parseDigits(bytes, 8, 2),
              let hour = parseDigits(bytes, 11, 2),
              let minute = parseDigits(bytes, 14, 2),
              let second = parseDigits(bytes, 17, 2),
              (1...9999).contains(year),
              (1...12).contains(month),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second) else {
            return nil
        }
        let maxDay = daysInMonth(year: year, month: month)
        guard (1...maxDay).contains(day) else { return nil }
        let days = daysSinceUnixEpoch(year: year, month: month, day: day)
        let seconds = days * 86_400 + Int64(hour * 3_600 + minute * 60 + second)
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    private static func parseDigits(_ bytes: [UInt8], _ start: Int, _ count: Int) -> Int? {
        var result = 0
        for index in start..<(start + count) {
            let byte = bytes[index]
            guard byte >= 48, byte <= 57 else { return nil }
            result = result * 10 + Int(byte - 48)
        }
        return result
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return leap ? 29 : 28
        default: return 0
        }
    }

    /// Howard Hinnant's civil-to-days algorithm (proleptic Gregorian calendar,
    /// days relative to 1970-01-01).
    private static func daysSinceUnixEpoch(year: Int, month: Int, day: Int) -> Int64 {
        let adjustedYear = Int64(year - (month <= 2 ? 1 : 0))
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yearOfEra = adjustedYear - era * 400
        let dayOfYear = (153 * Int64(month + (month > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    private static func appleContentIdentifier(from properties: [CFString: Any]) -> String? {
        if let makerApple = properties[kCGImagePropertyMakerAppleDictionary] as? [CFString: Any],
           let value = makerApple.first(where: { String(describing: $0.key) == "17" })?.value as? String {
            return value
        }
        if let makerApple = properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any],
           let value = makerApple["17"] as? String {
            return value
        }
        return nil
    }

    private static func appleContentIdentifier(from metadata: [AVMetadataItem]) -> String? {
        metadata.first { item in
            let identifier = String(describing: item.identifier)
            let key = String(describing: item.key)
            return identifier.contains("com.apple.quicktime.content.identifier")
                || key.contains("com.apple.quicktime.content.identifier")
        }?.stringValue
    }

    private static func parseOffset(_ value: String) -> Int? {
        guard value.count >= 6 else { return nil }
        let sign = value.first == "-" ? -1 : 1
        let components = value.dropFirst().split(separator: ":")
        guard components.count == 2,
              let hours = Int(components[0]),
              let minutes = Int(components[1]) else { return nil }
        return sign * (hours * 60 + minutes)
    }

    private static func coordinate(from gps: [CFString: Any]?) -> (latitude: Double, longitude: Double)? {
        guard let gps,
              let latitude = (gps[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue,
              let longitude = (gps[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue else { return nil }
        let latitudeRef = (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased()
        let longitudeRef = (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased()
        let signedLatitude = latitudeRef == "S" ? -latitude : latitude
        let signedLongitude = longitudeRef == "W" ? -longitude : longitude
        guard (-90...90).contains(signedLatitude), (-180...180).contains(signedLongitude) else { return nil }
        return ImportLocation.usable(latitude: signedLatitude, longitude: signedLongitude)
    }

    static func sha256(data: Data) -> String {
        hexString(for: SHA256.hash(data: data))
    }

    static func sha256(url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw MediaMetadataReaderError.unreadable(url)
        }
        defer { try? handle.close() }
        var digest = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            digest.update(data: chunk)
        }
        return hexString(for: digest.finalize())
    }

    private static func hexString(for digest: SHA256Digest) -> String {
        var output = [UInt8]()
        output.reserveCapacity(SHA256.byteCount * 2)
        for byte in digest {
            output.append(hexDigits[Int(byte >> 4)])
            output.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: output, as: UTF8.self)
    }
}
