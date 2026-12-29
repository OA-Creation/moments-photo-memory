// The program of scripts/photos_probe.py: made-up pictures in Apple Photos, in
// two macOS users set aside for tests that share one test account, to learn
// whether a picture's file name, a mark inside the file and Apple's
// cross-device ID survive iCloud Photos (docs/sharing-lab.md).
//
// It runs only in the user its folder names, saves only pictures it draws
// itself, and reads only those: it knows them by sizes the script wrote down.
// If the library holds any other picture it reports how many, and does
// nothing else until it is started again.
import AppKit
import CoreText
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

let root = URL(fileURLWithPath: "/Users/Shared/MomentsPhotosProbe", isDirectory: true)
let mark = "MomentsSaved1"

struct Role: Decodable { let user: String }

struct Command: Decodable {
    let id: String
    let width: Int
    let height: Int
    let name: String
    let label: String
    /// False for the plain picture that only shows whether iCloud Photos carries anything across.
    let marked: Bool
}

struct Resource: Codable, Equatable {
    let type: Int
    let name: String
}

/// What this user's library says about one picture.
struct Look: Codable, Equatable {
    var copies: Int
    var resources: [Resource]
    var cloud: String?
    var cloudError: String?
    /// Whether the mark is in the original's bytes; nil while they are not on this Mac.
    var marked: Bool?
}

struct Seen: Codable {
    let at: Double
    let look: Look
}

struct State: Codable {
    var at = 0.0
    var started = 0.0
    /// The first whole look at the library: a picture first seen then may have been there for long.
    var firstLook: Double?
    var phase = "starting"
    var total = 0
    var strangers = 0
    var done: [String: String] = [:]
    var seen: [String: [Seen]] = [:]
}

func readJSON<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
}

func key(_ width: Int, _ height: Int) -> String { "\(width)x\(height)" }

func picture(_ command: Command) throws -> Data {
    let space = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil, width: command.width, height: command.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { throw CocoaError(.fileWriteUnknown) }
    let colors = [CGColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1), CGColor(red: 0.8, green: 0.6, blue: 0.4, alpha: 1)]
    if let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil) {
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: command.width, y: command.height), options: [])
    }
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 110, nil)
    let attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
    ]
    context.textPosition = CGPoint(x: 60, y: CGFloat(command.height) / 2)
    CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: command.label, attributes: attributes)), context)
    let out = NSMutableData()
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    let exif: [CFString: Any] = [kCGImagePropertyExifUserComment: mark]
    let properties: [CFString: Any] = command.marked ? [kCGImagePropertyExifDictionary: exif] : [:]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    return out as Data
}

func hasMark(_ data: Data) -> Bool {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
    else { return false }
    return (exif[kCGImagePropertyExifUserComment] as? String) == mark
}

/// The bytes of a resource, only if they are on this Mac already.
func localBytes(_ resource: PHAssetResource) -> Data? {
    final class Box: @unchecked Sendable { var data = Data(); var failed = false }
    let box = Box(), finished = DispatchSemaphore(value: 0)
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = false
    PHAssetResourceManager.default().requestData(for: resource, options: options) { (part: Data) in
        box.data.append(part)
    } completionHandler: { (error: Error?) in
        box.failed = error != nil
        finished.signal()
    }
    guard finished.wait(timeout: .now() + 20) == .success, !box.failed else { return nil }
    return box.data
}

final class Probe: @unchecked Sendable {
    let folder: URL
    let show: @Sendable (String) -> Void
    var state = State()
    /// Pictures once known by their size, by this library's own ID: a crop or
    /// a turn in Photos changes the size, and they stay ours.
    private var ours: [String: String]
    private var oursFile: URL { folder.appendingPathComponent("ours.json") }

    init(folder: URL, show: @escaping @Sendable (String) -> Void) {
        self.folder = folder
        self.show = show
        ours = readJSON([String: String].self, folder.appendingPathComponent("ours.json")) ?? [:]
        state.started = Date().timeIntervalSince1970
    }

    func write() {
        state.at = Date().timeIntervalSince1970
        guard let data = try? JSONEncoder().encode(state) else { return }
        let url = folder.appendingPathComponent("state.json")
        try? data.write(to: url, options: .atomic)
        // The folder itself is open to this user and the one that runs the script only.
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }

    func run() {
        write()
        let asked = DispatchSemaphore(value: 0)
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { (_: PHAuthorizationStatus) in asked.signal() }
        asked.wait()
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            state.phase = "notAllowed"
            write()
            show("没有得到照片权限。请告诉我们，先不要改别的。")
            return
        }
        while true {
            autoreleasepool { turn() }
            write()
            if state.phase == "strangers" {
                show("这个照片图库里有别的照片，测试已停下。\n请告诉我们，先不要改别的。")
                return
            }
            show(readJSON(String.self, folder.appendingPathComponent("say.json")) ?? "好了，可以做下一步。别关这个窗口。")
            Thread.sleep(forTimeInterval: 2)
        }
    }

    /// False when the library holds a picture that is not one of ours.
    private func look() -> Bool {
        let known = Set(readJSON([String].self, folder.appendingPathComponent("known.json")) ?? [])
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        let all = PHAsset.fetchAssets(with: options)
        var mine: [String: [PHAsset]] = [:]
        var strangers = 0
        let before = ours
        all.enumerateObjects { (asset: PHAsset, _: Int, _: UnsafeMutablePointer<ObjCBool>) in
            let size = key(asset.pixelWidth, asset.pixelHeight)
            if let name = self.ours[asset.localIdentifier] ?? (known.contains(size) ? size : nil) {
                self.ours[asset.localIdentifier] = name
                mine[name, default: []].append(asset)
            } else {
                strangers += 1
            }
        }
        if ours != before, let data = try? JSONEncoder().encode(ours) { try? data.write(to: oursFile, options: .atomic) }
        state.total = all.count
        state.strangers = strangers
        guard strangers == 0 else { return false }
        let now = Date().timeIntervalSince1970
        for (name, assets) in mine {
            guard let asset = assets.first else { continue }
            let found = PHAssetResource.assetResources(for: asset)
            let resources = found.map { (one: PHAssetResource) -> Resource in Resource(type: one.type.rawValue, name: one.originalFilename) }
                .sorted { ($0.type, $0.name) < ($1.type, $1.name) }
            var look = Look(copies: assets.count, resources: resources)
            switch PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: [asset.localIdentifier])[asset.localIdentifier] {
            case .success(let id)?: look.cloud = id.stringValue
            case .failure(let error)?: look.cloudError = "\((error as NSError).domain) \((error as NSError).code)"
            case nil: look.cloudError = "no answer"
            }
            let last = state.seen[name]?.last?.look
            if let marked = last?.marked, last?.resources == resources {
                look.marked = marked
            } else if let original = found.first(where: { $0.type == .photo }), let bytes = localBytes(original) {
                look.marked = hasMark(bytes)
            }
            if look != last, (state.seen[name]?.count ?? 0) < 200 {
                state.seen[name, default: []].append(Seen(at: now, look: look))
            }
        }
        if state.firstLook == nil { state.firstLook = now }
        return true
    }

    private func turn() {
        guard look() else {
            state.phase = "strangers"
            return
        }
        state.phase = "ready"
        guard let command = readJSON(Command.self, folder.appendingPathComponent("command.json")), state.done[command.id] == nil else { return }
        // Once per command, also after a restart: a second save would be a second picture.
        let once = folder.appendingPathComponent("done-\(command.id)")
        guard !FileManager.default.fileExists(atPath: once.path) else {
            state.done[command.id] = "started before"
            return
        }
        do {
            try Data().write(to: once, options: .withoutOverwriting)
            let bytes = try picture(command)
            try PHPhotoLibrary.shared().performChangesAndWait {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = command.name
                options.uniformTypeIdentifier = UTType.jpeg.identifier
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: bytes, options: options)
            }
            state.done[command.id] = "saved"
        } catch {
            state.done[command.id] = "failed: \((error as NSError).domain) \((error as NSError).code)"
        }
    }
}

let user = NSUserName()
let folder = ["first", "second"].map { root.appendingPathComponent($0, isDirectory: true) }.first {
    readJSON(Role.self, $0.appendingPathComponent("role.json"))?.user == user
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 140), styleMask: [.titled], backing: .buffered, defer: false)
window.title = "Moments 照片测试"
let label = NSTextField(wrappingLabelWithString: "请在弹出的窗口里点允许访问全部照片。")
label.font = .systemFont(ofSize: 17)
label.frame = NSRect(x: 24, y: 24, width: 412, height: 92)
window.contentView?.addSubview(label)
window.center()
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)

// Kept for as long as the program runs, or macOS slows it down in the background.
let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Photos probe")
if let folder {
    let probe = Probe(folder: folder) { (text: String) in
        DispatchQueue.main.async { label.stringValue = text }
    }
    Thread.detachNewThread { probe.run() }
} else {
    label.stringValue = "这个系统用户不用来测试，什么都没有做。\n请告诉我们，按 Command-Q 退出。"
}
app.run()
