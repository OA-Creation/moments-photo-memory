import Foundation

struct PeopleMediaDescriptor: Sendable {
    let id: String
    let bookmarkData: Data?
    let photosLocalIdentifier: String?

    init(id: String, bookmarkData: Data?, photosLocalIdentifier: String?) {
        self.id = id
        self.bookmarkData = bookmarkData
        self.photosLocalIdentifier = photosLocalIdentifier
    }

    init(_ item: MediaItem) {
        id = item.id
        bookmarkData = item.originalBookmarkData
        photosLocalIdentifier = item.photosLocalIdentifier
    }
}
