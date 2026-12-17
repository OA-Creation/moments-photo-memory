// high-risk: sharing: iOS Share Extension entry point staging 1-9 images into the App Group inbox
import CryptoKit
import Foundation
import ImageIO
import MomentsCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@objc(ShareExtensionViewController)
final class ShareExtensionViewController: UIViewController {
    private let viewModel = ShareExtensionViewModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(Paper.canvas)
        let root = ShareExtensionView(
            viewModel: viewModel,
            onCancel: { [weak self] in self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled)) },
            onSubmit: { [weak self] in self?.submitAndFinish() }
        )
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host); view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)

        viewModel.loadContext(from: Self.liveQueue())
        let providers = Self.imageProviders(from: extensionContext)
        Task { [weak self] in await self?.viewModel.loadImages(from: providers) }
    }

    private func submitAndFinish() {
        guard let queue = Self.liveQueue() else {
            viewModel.errorKey = "Could not save to Moments. Open Moments and try again."; return
        }
        Task { @MainActor [weak self] in
            guard let self, self.viewModel.stageToInbox(using: queue) else { return }
            PaperAnnouncement.post(String(localized: "Saved to Moments", table: "Recent"))
            try? await Task.sleep(for: .seconds(ShareExtensionQueue.confirmationDurationSeconds))
            self.extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private static func liveQueue() -> ShareExtensionQueue? {
        let groupID = ShareExtensionAppGroup.resolve(
            infoPlistValue: Bundle.main.object(forInfoDictionaryKey: ShareExtensionAppGroup.infoPlistKey) as? String,
            bundleIdentifier: Bundle.main.bundleIdentifier
        )
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { return nil }
        return ShareExtensionQueue(rootURL: container.appendingPathComponent(ShareExtensionQueue.inboxFolderName, isDirectory: true))
    }

    private static func imageProviders(from context: NSExtensionContext?) -> [NSItemProvider] {
        ((context?.inputItems as? [NSExtensionItem]) ?? [])
            .flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
    }
}

enum ShareExtensionImageLoader {
    struct LoadedImage: Sendable { let staged: ShareExtensionStagedImage; let previewJPEG: Data }

    private static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy:MM:dd HH:mm:ss"; return f
    }()

    static func load(provider: NSItemProvider) async -> LoadedImage? {
        if let url: URL = await withCheckedContinuation({ c in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in c.resume(returning: item as? URL) }
        }) {
            return process(source: CGImageSourceCreateWithURL(url as CFURL, nil))
        }
        if let data: Data = await withCheckedContinuation({ c in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in c.resume(returning: data) }
        }) {
            return process(source: CGImageSourceCreateWithData(data as CFData, nil))
        }
        return nil
    }

    private static func process(source: CGImageSource?) -> LoadedImage? {
        guard let source else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawDate = (props?[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] as? String
            ?? (props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFDateTime] as? String
        let captureDate = rawDate.flatMap { exifDateFormatter.date(from: $0) }
        let opts: (Int) -> CFDictionary = { size in [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: size
        ] as CFDictionary }
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts(2048)),
              let fullJPEG = encodeJPEG(cg, quality: 0.82) else { return nil }
        let thumbJPEG = CGImageSourceCreateThumbnailAtIndex(source, 0, opts(240)).flatMap { encodeJPEG($0, quality: 0.75) } ?? fullJPEG
        let hash = SHA256.hash(data: fullJPEG).map { String(format: "%02x", $0) }.joined()
        return LoadedImage(
            staged: ShareExtensionStagedImage(jpegData: fullJPEG, captureDate: captureDate, contentHash: hash, pixelWidth: cg.width, pixelHeight: cg.height),
            previewJPEG: thumbJPEG
        )
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (out as Data) : nil
    }
}
