// high-risk: sharing: which photos wait before their small picture is tried again
import Foundation
import MomentsCore
import os
#if os(macOS)
import AppKit
#endif

/// The app's one memory of small pictures that could not be made
/// (`PreviewMisses` has the rules). `SharedPreviewProducer` asks it before it
/// loads a picture, so the shared zone, the person's own zone and both ways of
/// syncing keep to the same waits.
enum SharedPreviewMisses {
    typealias Source = SharedPreviewProducer.Source

    private static let state = OSAllocatedUnfairLock(initialState: PreviewMisses())

    static var news: UInt64 { state.withLock { $0.news } }

    /// What Moments may read of Photos. Asked once per pass: it is part of
    /// what a miss was about, so changed access looks at everything again.
    static func photosAccess() -> Int {
        PhotoKitAccess.system.authorizationStatus.rawValue
    }

    static func waits(_ source: Source, in files: SharedPreviewFiles, access: Int) -> Bool {
        let missing = picture(of: source, in: files)
        guard state.withLock({ !$0.isEmpty }) else { return false }
        let readFrom: Int = fingerprint(of: source, access: access)
        return state.withLock { $0.waits(missing, source: readFrom, now: .now) }
    }

    /// The photos of `sources` that wait.
    static func waiting(_ sources: [Source], in files: SharedPreviewFiles) -> Set<String> {
        guard !sources.isEmpty, state.withLock({ !$0.isEmpty }) else { return [] }
        let access: Int = photosAccess()
        return Set(sources.lazy.filter { waits($0, in: files, access: access) }.map(\.mediaID))
    }

    static func missed(_ source: Source, in files: SharedPreviewFiles, access: Int, news: UInt64) {
        #if os(macOS)
        _ = diskWatch
        #endif
        let missing = picture(of: source, in: files)
        let readFrom: Int = fingerprint(of: source, access: access)
        state.withLock { $0.missed(missing, source: readFrom, news: news, now: .now) }
    }

    static func made(_ source: Source, in files: SharedPreviewFiles) {
        let missing = picture(of: source, in: files)
        state.withLock { $0.made(missing) }
    }

    static func photosChanged(_ localIdentifiers: [String]) {
        guard !localIdentifiers.isEmpty else { return }
        state.withLock { $0.photosChanged(localIdentifiers) }
    }

    static func lookAgainAtAll() {
        state.withLock { $0.lookAgainAtAll() }
    }

    private static func picture(of source: Source, in files: SharedPreviewFiles) -> PreviewMisses.Picture {
        PreviewMisses.Picture(
            folder: files.folder.path,
            id: source.photosLocalIdentifier ?? source.mediaID,
            isInPhotos: source.photosLocalIdentifier != nil
        )
    }

    private static func fingerprint(of source: Source, access: Int) -> Int {
        var hasher = Hasher()
        // `Data` by itself hashes only its first bytes, alike in many bookmarks.
        source.bookmark?.withUnsafeBytes { hasher.combine(bytes: $0) }
        hasher.combine(source.pixelWidth)
        hasher.combine(source.pixelHeight)
        if source.photosLocalIdentifier != nil { hasher.combine(access) }
        return hasher.finalize()
    }

    #if os(macOS)
    /// From the first miss on, for as long as the app runs.
    private static let diskWatch: Void = {
        _ = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: nil
        ) { _ in
            state.withLock { $0.diskConnected() }
        }
    }()
    #endif
}
