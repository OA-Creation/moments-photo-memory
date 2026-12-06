// The Mac half of the iPhone test app's self-check (iPhone plan, D1). Reads
// this Mac's Photos library, which must be the iCloud Photos library of the
// same Apple account as the phone. Run through scripts/iphone_selfcheck.sh,
// in the Terminal app (macOS asks Terminal for access to Photos).
//
//   iphone_selfcheck_mac sample COUNT OUT.json
//       COUNT photos spread over the whole library, with their iCloud
//       identifiers, for the phone to look up.
//   iphone_selfcheck_mac verify PHONE-REPORT.json OUT.json [WAIT-MINUTES]
//       Looks the phone's newest photos up on this Mac, waits (default 30
//       minutes) for the photo taken during the check to reach this Mac,
//       writes the details to OUT.json and prints only the numbers.
//
// The files hold identifiers and dates of real photos: they stay on the
// owner's Mac and never go into the repository or the project folder.
import Foundation
import Photos

struct PhotoFacts: Codable {
    var cloudIdentifier: String
    var creationDate: Date?
    var pixelWidth: Int
    var pixelHeight: Int
}

struct Sample: Codable {
    var kind = "moments-selfcheck-sample-1"
    var photos: [PhotoFacts]
}

struct Tally: Codable {
    var total = 0, matched = 0, differentDate = 0, differentSize = 0, notFound = 0
}

struct NewPhoto: Codable {
    var creationDate: Date
    var cloudIdentifier: String?
    var secondsToCloudIdentifier: Double?
    var gaveUpAfterSeconds: Double?
}

struct PhoneReport: Codable {
    var kind: String
    var access: String
    var macSample: Tally?
    var latest: [PhotoFacts]
    var latestWithoutIdentifier: Int
    var newPhoto: NewPhoto?
    var finished: Bool
}

struct MacResult: Codable {
    var phoneLatest: Tally
    var phoneLatestNotFound: [String]
    var newPhotoSecondsOnMac: Double?
    var newPhotoGaveUpAfterSeconds: Double?
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("iphone_selfcheck_mac: \(message)\n".utf8))
    exit(1)
}

func requireAccess() {
    var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    if status == .notDetermined {
        let done = DispatchSemaphore(value: 0)
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { granted in
            status = granted
            done.signal()
        }
        done.wait()
    }
    guard status == .authorized else {
        fail("no full access to Photos (\(status.rawValue)). Run it in the Terminal app and allow access, or turn Terminal on in System Settings › Privacy & Security › Photos.")
    }
}

func facts(_ asset: PHAsset, _ cloud: String) -> PhotoFacts {
    PhotoFacts(cloudIdentifier: cloud, creationDate: asset.creationDate,
               pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight)
}

func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return encoder
}

func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return decoder
}

func write<T: Encodable>(_ value: T, to path: String) {
    do {
        try encoder().encode(value).write(to: URL(fileURLWithPath: path), options: .atomic)
    } catch {
        fail("cannot write \(path): \(error)")
    }
}

/// The asset an iCloud identifier names on this Mac, if any.
func lookUp(_ identifiers: [String]) -> [String: PHAsset] {
    guard !identifiers.isEmpty else { return [:] }
    let mappings = PHPhotoLibrary.shared().localIdentifierMappings(for: identifiers.map { PHCloudIdentifier(stringValue: $0) })
    var localByCloud: [String: String] = [:]
    for (cloud, result) in mappings {
        if case .success(let local) = result { localByCloud[cloud.stringValue] = local }
    }
    guard !localByCloud.isEmpty else { return [:] }
    var assetByLocal: [String: PHAsset] = [:]
    PHAsset.fetchAssets(withLocalIdentifiers: Array(localByCloud.values), options: nil)
        .enumerateObjects { asset, _, _ in assetByLocal[asset.localIdentifier] = asset }
    var found: [String: PHAsset] = [:]
    for (cloud, local) in localByCloud {
        if let asset = assetByLocal[local] { found[cloud] = asset }
    }
    return found
}

func sample(count: Int, out: String) {
    let options = PHFetchOptions()
    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
    let all = PHAsset.fetchAssets(with: options)
    guard all.count > 0 else { fail("this Mac's Photos library is empty") }
    // COUNT slots evenly spread from the oldest photo to the newest; each
    // slot takes the first of three neighbours that has an identifier.
    let slots = min(count, all.count)
    var candidates: [[PHAsset]] = []
    for slot in 0..<slots {
        let base = slots == 1 ? 0 : slot * (all.count - 1) / (slots - 1)
        candidates.append((base..<min(base + 3, all.count)).map { all.object(at: $0) })
    }
    let locals = Array(Set(candidates.joined().map(\.localIdentifier)))
    let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: locals)
    var photos: [PhotoFacts] = []
    var chosen: Set<String> = []
    for slot in candidates {
        for asset in slot where !chosen.contains(asset.localIdentifier) {
            if case .success(let cloud)? = mappings[asset.localIdentifier] {
                photos.append(facts(asset, cloud.stringValue))
                chosen.insert(asset.localIdentifier)
                break
            }
        }
    }
    guard !photos.isEmpty else { fail("no photo of this library has an iCloud identifier: is iCloud Photos on?") }
    write(Sample(photos: photos), to: out)
    print("sample: \(photos.count) photos spread over \(all.count) (\(slots - photos.count) slots without an identifier)")
}

func verify(report path: String, out: String, waitMinutes: Double) {
    guard let data = FileManager.default.contents(atPath: path),
          let report = try? decoder().decode(PhoneReport.self, from: data)
    else { fail("cannot read the phone's report at \(path)") }

    let found = lookUp(report.latest.map(\.cloudIdentifier))
    var tally = Tally()
    var notFound: [String] = []
    for expected in report.latest {
        tally.total += 1
        guard let asset = found[expected.cloudIdentifier] else {
            tally.notFound += 1
            notFound.append(expected.cloudIdentifier)
            continue
        }
        let actual = facts(asset, expected.cloudIdentifier)
        if let wanted = expected.creationDate, let seen = actual.creationDate, abs(wanted.timeIntervalSince(seen)) > 2 {
            tally.differentDate += 1
        } else if expected.pixelWidth != actual.pixelWidth || expected.pixelHeight != actual.pixelHeight {
            tally.differentSize += 1
        } else {
            tally.matched += 1
        }
    }

    var result = MacResult(phoneLatest: tally, phoneLatestNotFound: notFound)
    if let photo = report.newPhoto, let cloud = photo.cloudIdentifier {
        let deadline = Date().addingTimeInterval(waitMinutes * 60)
        while true {
            if lookUp([cloud])[cloud] != nil {
                result.newPhotoSecondsOnMac = Date().timeIntervalSince(photo.creationDate)
                break
            }
            if Date() > deadline {
                result.newPhotoGaveUpAfterSeconds = Date().timeIntervalSince(photo.creationDate)
                break
            }
            Thread.sleep(forTimeInterval: 5)
        }
    }
    write(result, to: out)

    // Numbers only: these lines may be copied into the project's notes.
    func seconds(_ value: Double?) -> String { value.map { "\(Int($0.rounded())) s" } ?? "-" }
    print("access on the phone: \(report.access); check finished: \(report.finished)")
    if let mac = report.macSample {
        print("Mac -> phone: \(mac.matched)/\(mac.total) matched (not found \(mac.notFound), other time \(mac.differentDate), other size \(mac.differentSize))")
    } else {
        print("Mac -> phone: not run")
    }
    print("phone -> Mac: \(tally.matched)/\(tally.total) matched (not found \(tally.notFound), other time \(tally.differentDate), other size \(tally.differentSize)); newest photos without an identifier on the phone: \(report.latestWithoutIdentifier)")
    if let photo = report.newPhoto {
        print("new photo: identifier on the phone after \(seconds(photo.secondsToCloudIdentifier)) (gave up after \(seconds(photo.gaveUpAfterSeconds))); on this Mac after \(seconds(result.newPhotoSecondsOnMac)) (gave up after \(seconds(result.newPhotoGaveUpAfterSeconds)))")
    } else {
        print("new photo: not taken")
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "sample" where arguments.count == 3:
    guard let count = Int(arguments[1]), count > 0 else { fail("COUNT must be a positive number") }
    requireAccess()
    sample(count: count, out: arguments[2])
case "verify" where arguments.count == 3 || arguments.count == 4:
    let wait = arguments.count == 4 ? Double(arguments[3]) ?? 30 : 30
    requireAccess()
    verify(report: arguments[1], out: arguments[2], waitMinutes: wait)
default:
    fail("usage: iphone_selfcheck_mac sample COUNT OUT.json | verify PHONE-REPORT.json OUT.json [WAIT-MINUTES]")
}
