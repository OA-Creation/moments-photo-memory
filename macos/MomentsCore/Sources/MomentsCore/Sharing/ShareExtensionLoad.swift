import Foundation

/// One slot per provider after the share extension's selection limit is applied.
public struct ShareExtensionLoad: Sendable {
    private var slots: [ShareExtensionStagedImage?]
    private var previewIndex: Int?
    public private(set) var previewJPEG: Data?

    public init(count: Int) {
        slots = Array(repeating: nil, count: count)
    }

    public var images: [ShareExtensionStagedImage] { slots.compactMap { $0 } }
    public var failedCount: Int { slots.count - images.count }
    public var canRetry: Bool { failedCount > 0 }
    public var canSubmit: Bool { !slots.isEmpty && !canRetry }
    public var canSubmitPartial: Bool { canRetry && !images.isEmpty }

    /// Decode serially. An earlier recovered photo can replace the current preview.
    public mutating func fillMissing(
        using load: (Int, Bool) async -> (ShareExtensionStagedImage, Data?)?
    ) async {
        for index in slots.indices where slots[index] == nil {
            guard !Task.isCancelled else { return }
            let needsPreview = index < (previewIndex ?? slots.count)
            guard let (image, preview) = await load(index, needsPreview) else { continue }
            slots[index] = image
            if needsPreview, let preview {
                previewIndex = index
                previewJPEG = preview
            }
        }
    }
}
