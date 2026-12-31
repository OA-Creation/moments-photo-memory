import AppKit
import CoreGraphics
import MomentsCore
import SwiftUI

/// One photo with what everybody wrote beside it (approved mock-up m12; the
/// field and the buttons on the right come with writing, saving and taking
/// out). The arrow keys go to the next photo; Escape, Space and a double
/// click close it, as in Photos.
struct FriendPhotoSheet: View { // design-allow: sheet-shell the approved m12 has no title bar: the photo fills the page
    let model: FriendReadingModel
    let size: CGSize
    let onClose: () -> Void
    @State private var current: String
    @FocusState private var isFocused: Bool

    init(model: FriendReadingModel, first: String, size: CGSize, onClose: @escaping () -> Void) {
        self.model = model
        self.size = size
        self.onClose = onClose
        _current = State(initialValue: first)
    }

    private var photos: [FriendChapterPage.Photo] { model.page?.pictures ?? [] }

    var body: some View {
        let shown: FriendChapterPage.Photo? = photos.first { $0.id == current }
        HStack(spacing: 0) {
            Group {
                if let shown {
                    FriendLargePhoto(model: model, photo: shown, onClose: onClose)
                        .id(shown.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Paper.well)
            side(shown)
                .frame(width: 300)
                .background(Paper.raised)
        }
        .frame(width: size.width, height: size.height)
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onAppear { isFocused = true }
        .onKeyPress(.leftArrow) { page(-1) ? .handled : .ignored }
        .onKeyPress(.rightArrow) { page(1) ? .handled : .ignored }
        .onKeyPress(.space) {
            onClose()
            return .handled
        }
        // Taken out while it was open, or the whole page is gone.
        .onChange(of: shown == nil, initial: true) { (_: Bool, isGone: Bool) in
            if isGone { onClose() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.photo")
    }

    private func page(_ step: Int) -> Bool {
        guard let index = photos.firstIndex(where: { $0.id == current }), photos.indices.contains(index + step) else { return false }
        current = photos[index + step].id
        return true
    }

    private func side(_ shown: FriendChapterPage.Photo?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let name = shown?.addedBy.flatMap(FriendWords.name) {
                    Text(verbatim: name)
                        .font(PaperType.title)
                        .foregroundStyle(Paper.ink)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("friends.photo.name")
                }
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .foregroundStyle(Paper.ink)
                        .padding(4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help(String(localized: "Close"))
                .accessibilityLabel(String(localized: "Close"))
                .accessibilityIdentifier("friends.photo.close")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(shown?.words ?? []) { (words: FriendChapterPage.Words) in
                        FriendWordsRow(words: words, faceSide: 28, nameFont: .caption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
    }
}

private struct FriendLargePhoto: View {
    let model: FriendReadingModel
    let photo: FriendChapterPage.Photo
    let onClose: () -> Void
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var zoom = PhotoZoomController()
    @State private var image: CGImage?
    @State private var size: CGSize = .zero

    private struct Attempt: Hashable {
        let side: Int
        let attempt: Int
    }

    var body: some View {
        let shown: CGImage? = image ?? photo.photo.flatMap { FriendReadingImages.shared.image(of: $0) }
        ZStack {
            if let shown, size.width > 0 {
                let points = CGSize(width: shown.width, height: shown.height)
                PhotoZoomView(
                    controller: zoom, photoID: photo.id, image: NSImage(cgImage: shown, size: points), softImage: nil, sharpOpacity: 1,
                    fittedSize: Self.fitted(points, in: size), hidesPhoto: false, reduceMotion: reduceMotion, title: label,
                    canPressForLivePhoto: false, onZoomStateChange: { (_: PhotoZoomState) in }, onPressAtFit: { (_: Bool) in },
                    onDoubleClickClose: onClose, isInSheet: true
                )
            } else if let id = photo.photo, model.isFailed(id) {
                FriendPhotoGap(look: .notLoaded)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGSize.self) { (proxy: GeometryProxy) -> CGSize in
            proxy.size
        } action: { (new: CGSize) in
            size = new
        }
        .task(id: Attempt(side: side, attempt: model.attempt)) {
            guard side > 0, let id = photo.photo else { return }
            image = await FriendReadingImages.shared.load(id, for: model, side: side) ?? image
        }
    }

    private var label: String {
        let caption: String = FriendWords.caption(photo)
        return caption.isEmpty ? String(localized: "Photo") : caption
    }

    /// Larger than shown, so that a photo made larger is sharp.
    private var side: Int { Int(max(size.width, size.height) * displayScale * 1.5) }

    private static func fitted(_ image: CGSize, in box: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0 else { return .zero }
        let scale: CGFloat = min(box.width / image.width, box.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }
}
