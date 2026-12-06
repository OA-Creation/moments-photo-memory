import Foundation

/// Photos for a memory book or archive export. The reading and writing are in
/// MemoryBookPDF.swift (Mac only); where each photo can be read from is here,
/// so the collector that gathers it is shared with the iPhone.
enum MemoryBookImages {
    /// Where one photo can be read from, gathered on the store's context.
    struct Source: Sendable {
        let id: String
        let original: PeopleMediaDescriptor
        /// The other person's photo, when only its shared preview is here.
        let sharedPreview: URL?
        let thumbnail: ThumbnailSource
        /// Width over height, from the library; 4:3 when unknown.
        let aspectRatio: Double?
    }
}
