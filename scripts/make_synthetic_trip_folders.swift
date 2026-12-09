// Writes three folders of small synthetic JPEGs for the UI test of review
// item 16 (photos of one trip imported in two batches):
//
//   Phone     a phone's photos: one a day at home near 0,0 over 200 days,
//             and two four-day trips about 150 km away (days 60-63 and
//             120-123, from 2024-01-01 UTC), six photos a day on the first
//             and seven on the second, so the two chapters' counts differ,
//             with GPS.
//   Camera A  a camera's card from the first trip: four photos a day on
//             days 60-63, without GPS.
//   Camera B  the same from the second trip, days 120-123.
//
// Everything is generated; no real photos, places or people. The same call
// always writes the same files.
//
// Usage: swift scripts/make_synthetic_trip_folders.swift <output-folder>
// The output folder must be outside the repository.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write("usage: swift scripts/make_synthetic_trip_folders.swift <output-folder>\n".data(using: .utf8)!)
    exit(2)
}
let output = URL(fileURLWithPath: arguments[1]).standardizedFileURL
let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
// Resolve symlinks of the deepest existing ancestor and compare without case,
// since macOS volumes are usually case-insensitive.
func resolvedPath(_ url: URL) -> String {
    var existing = url
    var rest: [String] = []
    while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
        rest.insert(existing.lastPathComponent, at: 0)
        existing.deleteLastPathComponent()
    }
    var resolved = existing.resolvingSymlinksInPath()
    for component in rest { resolved.appendPathComponent(component) }
    return resolved.path.lowercased()
}
guard !resolvedPath(output).hasPrefix(resolvedPath(repoRoot) + "/"), resolvedPath(output) != resolvedPath(repoRoot) else {
    FileHandle.standardError.write("Refusing to write photos inside the repository.\n".data(using: .utf8)!)
    exit(2)
}

/// A fixed sequence, so every run writes the same files.
struct Sequence64 {
    var state: UInt64
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }
}

var random = Sequence64(state: 16)
let width = 480
let height = 360
let colorSpace = CGColorSpaceCreateDeviceRGB()

/// Shapes in different places, so no two photos look alike to the
/// perceptual hash.
func image() -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.setFillColor(CGColor(red: random.next(), green: random.next(), blue: random.next(), alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for _ in 0..<10 {
        context.setFillColor(CGColor(red: random.next(), green: random.next(), blue: random.next(), alpha: 0.5 + 0.5 * random.next()))
        let rect = CGRect(
            x: Double(width) * random.next(), y: Double(height) * random.next(),
            width: Double(width) * (0.05 + 0.4 * random.next()), height: Double(height) * (0.05 + 0.4 * random.next())
        )
        if random.next() < 0.5 { context.fillEllipse(in: rect) } else { context.fill(rect) }
    }
    return context.makeImage()!
}

let formatter = DateFormatter()
formatter.locale = Locale(identifier: "en_US_POSIX")
formatter.timeZone = TimeZone(identifier: "UTC")
formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
let yearStart = Date(timeIntervalSince1970: 1_704_067_200) // 2024-01-01 UTC

func writePhoto(_ folder: String, _ name: String, day: Int, hour: Double, place: (lat: Double, lon: Double)?) {
    let date = formatter.string(from: yearStart.addingTimeInterval(Double(day) * 86_400 + hour * 3_600))
    var properties: [CFString: Any] = [
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: date,
            kCGImagePropertyExifDateTimeDigitized: date,
            kCGImagePropertyExifOffsetTimeOriginal: "+00:00"
        ],
        kCGImageDestinationLossyCompressionQuality: 0.8
    ]
    if let place {
        properties[kCGImagePropertyGPSDictionary] = [
            kCGImagePropertyGPSLatitude: place.lat + 0.01 * random.next(),
            kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: place.lon + 0.01 * random.next(),
            kCGImagePropertyGPSLongitudeRef: "E"
        ]
    }
    let directory = output.appendingPathComponent(folder, isDirectory: true)
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        fatalError("Cannot create \(url.lastPathComponent)")
    }
    CGImageDestinationAddImage(destination, image(), properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { fatalError("Cannot write \(url.lastPathComponent)") }
}

let home = (lat: 0.01, lon: 0.02)
let away = (lat: 0.95, lon: 1.05)
let trips: [ClosedRange<Int>] = [60...63, 120...123]
let perDay: [Int] = [6, 7]
var counts: [String: Int] = [:]
for day in 0..<200 {
    if let trip = trips.firstIndex(where: { $0.contains(day) }) {
        for index in 0..<perDay[trip] {
            writePhoto("Phone", String(format: "IMG_%03d_%d.jpg", day, index), day: day, hour: 9 + 2 * Double(index), place: away)
            counts["Phone", default: 0] += 1
        }
    } else {
        writePhoto("Phone", String(format: "IMG_%03d.jpg", day), day: day, hour: 12, place: home)
        counts["Phone", default: 0] += 1
    }
}
for (folder, days) in [("Camera A", trips[0]), ("Camera B", trips[1])] {
    for day in days {
        for (index, hour) in [10.0, 12.5, 15.0, 17.5].enumerated() {
            writePhoto(folder, String(format: "DSC_%03d_%d.jpg", day, index), day: day, hour: hour, place: nil)
            counts[folder, default: 0] += 1
        }
    }
}
for folder in counts.keys.sorted() {
    print("Wrote \(counts[folder] ?? 0) synthetic photos to \(output.appendingPathComponent(folder).path)")
}
