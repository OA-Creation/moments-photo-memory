#if DEBUG
import Foundation
import Photos

/// The self-check's look-ups in this phone's photo library. Synchronous:
/// call them off the main actor.
enum SelfCheckPhotos {
    static func requestAccess() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    static func accessName(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .authorized: "full"
        case .limited: "limited"
        default: "denied"
        }
    }

    static func facts(of asset: PHAsset, cloudIdentifier: String) -> SelfCheck.PhotoFacts {
        SelfCheck.PhotoFacts(
            cloudIdentifier: cloudIdentifier,
            creationDate: asset.creationDate,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight
        )
    }

    /// Looks each of the Mac's photos up on this phone.
    static func lookUp(_ sample: [SelfCheck.PhotoFacts]) -> [SelfCheck.Comparison] {
        guard !sample.isEmpty else { return [] }
        let identifiers = sample.map { PHCloudIdentifier(stringValue: $0.cloudIdentifier) }
        let mappings = PHPhotoLibrary.shared().localIdentifierMappings(for: identifiers)
        var localByCloud: [String: String] = [:]
        for (cloud, result) in mappings {
            if case .success(let local) = result {
                localByCloud[cloud.stringValue] = local
            }
        }
        var assetByLocal: [String: PHAsset] = [:]
        if !localByCloud.isEmpty {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(localByCloud.values), options: nil)
            assets.enumerateObjects { asset, _, _ in
                assetByLocal[asset.localIdentifier] = asset
            }
        }
        return sample.map { expected in
            let asset = localByCloud[expected.cloudIdentifier].flatMap { assetByLocal[$0] }
            let found = asset.map { facts(of: $0, cloudIdentifier: expected.cloudIdentifier) }
            let outcome = SelfCheck.compare(expected: expected, found: found)
            return SelfCheck.Comparison(cloudIdentifier: expected.cloudIdentifier, outcome: outcome)
        }
    }

    /// This phone's newest photos and videos with their identifiers, and
    /// how many of them had none.
    static func latest(count: Int) -> (photos: [SelfCheck.PhotoFacts], withoutIdentifier: Int) {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = count
        let fetched = PHAsset.fetchAssets(with: options)
        var assets: [PHAsset] = []
        fetched.enumerateObjects { asset, _, _ in assets.append(asset) }
        guard !assets.isEmpty else { return ([], 0) }
        let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: assets.map(\.localIdentifier))
        var photos: [SelfCheck.PhotoFacts] = []
        var missing = 0
        for asset in assets {
            if case .success(let cloud)? = mappings[asset.localIdentifier] {
                photos.append(facts(of: asset, cloudIdentifier: cloud.stringValue))
            } else {
                missing += 1
            }
        }
        return (photos, missing)
    }

    /// The newest photo or video taken after `date`: its local identifier
    /// and when it was taken.
    static func newest(after date: Date) -> (localIdentifier: String, creationDate: Date)? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate > %@", date as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        guard let asset = PHAsset.fetchAssets(with: options).firstObject,
              let created = asset.creationDate
        else { return nil }
        return (asset.localIdentifier, created)
    }

    /// The iCloud identifier of one photo, once it has one.
    static func cloudIdentifier(ofLocal local: String) -> String? {
        let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: [local])
        if case .success(let cloud)? = mappings[local] {
            return cloud.stringValue
        }
        return nil
    }
}
#endif
