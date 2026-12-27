#if DEBUG
import CoreGraphics
import Foundation
import ImageIO
import MomentsCore
import UniformTypeIdentifiers

/// Made-up shared chapters with drawn pictures and no iCloud, for UI tests and
/// looking at the pages: `-MomentsUITesting -MomentsUITestChapterFriends`, with
/// `-MomentsUITestChapterFriendsOffline` or `-MomentsUITestChapterFriendsLoading`.
@MainActor
enum ChapterFriendsDemo {
    static func requested(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> InMemoryChapterFriends? {
        guard arguments.contains("-MomentsUITesting"), arguments.contains("-MomentsUITestChapterFriends") else { return nil }
        let friends = InMemoryChapterFriends(
            chapters: ChapterFriendsSamples.chapters, offers: ChapterFriendsSamples.offers,
            pictures: { (photoID: String) -> Data? in picture(for: photoID) }
        )
        if arguments.contains("-MomentsUITestChapterFriendsOffline") { friends.isOffline = true }
        if arguments.contains("-MomentsUITestChapterFriendsLoading") {
            friends.change(InMemoryChapterFriends.fromAFriend.id) { $0.state = .loading }
        }
        if arguments.contains("-MomentsUITestChapterFriendsMissing") {
            friends.change(InMemoryChapterFriends.mine.id) { $0.isMissingFromLibrary = true }
        }
        return friends
    }

    /// Hills under a sky, in colours that follow from the ID.
    static func picture(for photoID: String) -> Data? {
        let seed: Int = photoID.unicodeScalars.reduce(7) { ($0 * 31 + Int($1.value)) % 997 }
        let hue: CGFloat = CGFloat(seed % 10) / 40
        let size = CGSize(width: 900, height: seed % 3 == 0 ? 1_200 : 675)
        guard let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(red: 0.95 - hue, green: 0.82, blue: 0.65 + hue, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        for hill in 0..<3 {
            let shade: CGFloat = 0.62 - CGFloat(hill) * 0.14
            let top: CGFloat = size.height * (0.5 - CGFloat(hill) * 0.14)
            let left: CGFloat = CGFloat((seed * (hill + 3)) % 500) - 350
            context.setFillColor(red: shade * 0.8, green: shade, blue: shade * 0.7 + hue, alpha: 1)
            context.fillEllipse(in: CGRect(x: left, y: top - 700, width: 1_300, height: 700))
        }
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
#endif
