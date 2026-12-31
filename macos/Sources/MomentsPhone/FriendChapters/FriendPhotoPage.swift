import CoreGraphics
import MomentsCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// One photo with what everybody wrote under it (approved mock-ups p30, p21;
/// saving comes with its own task). Opens out of its place on the
/// page and closes back into it, also by pulling down; swipes to the next.
struct FriendPhotoPage: View {
    let model: FriendReadingModel
    @Binding var opened: FriendOpenedPhoto?
    let zoom: Namespace.ID
    @State private var current: String

    init(model: FriendReadingModel, opened: Binding<FriendOpenedPhoto?>, first: FriendOpenedPhoto, zoom: Namespace.ID) {
        self.model = model
        _opened = opened
        self.zoom = zoom
        _current = State(initialValue: first.id)
    }

    private var photos: [FriendChapterPage.Photo] { model.page?.pictures ?? [] }

    var body: some View {
        let shown: FriendChapterPage.Photo? = photos.first { $0.id == current }
        VStack(spacing: 0) {
            topBar(shown)
            TabView(selection: $current) {
                ForEach(photos) { (photo: FriendChapterPage.Photo) in
                    FriendPhotoWithWords(model: model, photo: photo, isShown: photo.id == current)
                        .tag(photo.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea(.container, edges: .bottom)
        }
        .background(Paper.canvas.ignoresSafeArea())
        .navigationTransition(.zoom(sourceID: current, in: zoom))
        // Taken out while it was open, or the whole page is gone.
        .onChange(of: shown == nil, initial: true) { (_: Bool, isGone: Bool) in
            if isGone { opened = nil }
        }
        .friendWriting(model, isOverPhoto: true)
        // The page may go while the field is over it.
        .onAppear { model.writing?.photoOpened() }
        .onDisappear { model.writing?.photoClosed() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("friends.photo")
    }

    private func topBar(_ shown: FriendChapterPage.Photo?) -> some View {
        HStack(spacing: 10) {
            PhoneGlassButton("Close", symbol: "xmark", iconOnly: true) { opened = nil }
                .fixedSize()
                .accessibilityIdentifier("friends.photo.close")
            Spacer(minLength: 0)
        }
        .overlay {
            if let name = shown?.addedBy.map({ FriendWords.friend(FriendWords.name($0)) }) {
                Text(verbatim: name)
                    .font(PaperType.heading)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .padding(.horizontal, PhoneMetrics.control + 10)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("friends.photo.name")
            }
        }
        .padding(.horizontal, PhoneMetrics.screenInset)
        .padding(.vertical, 8)
    }
}

private struct FriendPhotoWithWords: View {
    let model: FriendReadingModel
    let photo: FriendChapterPage.Photo
    let isShown: Bool
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var size: CGSize = .zero
    @State private var asksToRemove = false

    private struct Attempt: Hashable {
        let side: Int
        let attempt: Int
    }

    var body: some View {
        let shown: CGImage? = image ?? photo.photo.flatMap { FriendReadingImages.shared.image(of: $0) }
        let box = CGSize(width: size.width, height: height(of: shown))
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Group {
                    if let shown, box.height > 0 {
                        FriendZoomPicture(id: photo.id, image: shown, size: box, isShown: isShown)
                    } else if let id = photo.photo, model.isFailed(id) {
                        FriendPhotoGap(look: .notLoaded)
                    } else {
                        Paper.well
                    }
                }
                .frame(width: size.width > 0 ? size.width : nil, height: max(box.height, 1))
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isImage)
                .accessibilityLabel(Text(verbatim: label))
                // The pages beside it are built too.
                .accessibilityIdentifier(isShown ? "friends.photo.image" : "")
                if let writing = model.writing { buttons(writing) }
                ForEach(photo.words) { (words: FriendChapterPage.Words) in
                    FriendWordsRow(
                        words: words, faceSide: 32, nameFont: .footnote,
                        onEdit: model.writing?.mayEdit(words) == true ? { model.writing?.edit(words) } : nil,
                        onTakeOut: model.writing?.mayTakeOut(words) == true ? { model.writing?.takeOut($0) } : nil
                    )
                    .padding(.horizontal, PhoneMetrics.screenInset)
                }
                if let writing = model.writing, let id = photo.photo {
                    ForEach(writing.unsent(at: id)) { (words: FriendWritingModel.Unsent) in
                        FriendUnsentRow(words: words, writing: writing, faceSide: 32, nameFont: .footnote)
                            .padding(.horizontal, PhoneMetrics.screenInset)
                    }
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 48)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onGeometryChange(for: CGSize.self) { (proxy: GeometryProxy) -> CGSize in
            proxy.size
        } action: { (new: CGSize) in
            size = new
        }
        .task(id: Attempt(side: side, attempt: model.attempt)) {
            guard side > 0, let id = photo.photo else { return }
            image = await FriendReadingImages.shared.load(id, for: model, side: side) ?? image
        }
        .onDisappear { image = nil }
    }

    private func buttons(_ writing: FriendWritingModel) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if writing.mayWrite, let id = photo.photo {
                button(FriendWords.write, symbol: "pencil", id: "friends.photo.write") { writing.write(at: id) }
            }
            if writing.canTakeOut(photo) {
                button(String(localized: "Remove"), symbol: "trash", id: "friends.photo.remove") { asksToRemove = true }
                    .disabled(!writing.mayTakeOut(photo))
            }
        }
        .friendRemoveQuestion(isAsked: $asksToRemove) { writing.takeOut(photo.id) }
    }

    private func button(_ title: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.callout)
                Text(verbatim: title)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(Paper.accent)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var label: String {
        let caption: String = FriendWords.caption(photo)
        return caption.isEmpty ? String(localized: "Photo") : caption
    }

    /// Twice the width, so that a photo made larger with two fingers is sharp.
    private var side: Int { Int(size.width * displayScale * 2) }

    /// The whole photo, with room left for the words under it.
    private func height(of image: CGImage?) -> CGFloat {
        guard size.width > 0 else { return 0 }
        let ratio: CGFloat = image.map { CGFloat($0.height) / CGFloat(max($0.width, 1)) } ?? 2 / 3
        return min(size.width * ratio, size.height * (photo.words.isEmpty ? 0.86 : 0.66))
    }
}

/// While a photo is enlarged or two fingers are on it, no drag may close or
/// turn the page around it (motion.md 6.1). Every gesture further out waits
/// for this one to fail: at the photo's own size it does at the first move.
/// Otherwise it begins, so that they fail: failing when the finger lifts
/// would let them begin then.
private final class FriendPhotoHoldRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private var start: CGPoint = .zero

    init() {
        super.init(target: nil, action: nil)
        delegate = self
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    private var isEnlarged: Bool {
        guard let photo = view as? UIScrollView else { return false }
        return PhoneMediaViewerGesturePolicy.isZoomed(photo.zoomScale)
    }

    private func touches(in event: UIEvent) -> [UITouch] {
        (event.touches(for: self) ?? []).filter { (touch: UITouch) -> Bool in touch.phase != .ended && touch.phase != .cancelled }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if self.touches(in: event).count > 1 {
            hold()
        } else if let touch = touches.first {
            start = touch.location(in: nil)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state != .possible || isEnlarged || self.touches(in: event).count > 1 { return hold() }
        guard let touch = touches.first else { return }
        let now: CGPoint = touch.location(in: nil)
        if hypot(now.x - start.x, now.y - start.y) > 3 { state = .failed }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if self.touches(in: event).isEmpty { state = state == .possible ? .failed : .ended }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = state == .possible ? .failed : .cancelled }

    private func hold() { state = state == .possible ? .began : .changed }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard let photo = view, let around = other.view, around !== photo, photo.isDescendant(of: around) else { return false }
        return !(other is UITapGestureRecognizer) && !(other is UILongPressGestureRecognizer)
    }
}

/// Two fingers and a double tap make the photo larger, as everywhere in
/// Moments; at its own size every other drag belongs to the page around it.
private struct FriendZoomPicture: UIViewRepresentable {
    let id: String
    let image: CGImage
    let size: CGSize
    let isShown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> PhoneNativeZoomScrollView.Coordinator {
        PhoneNativeZoomScrollView.Coordinator(onZoomStateChange: { (_: Bool) in }, onWillZoomIn: {}, onSingleTap: {})
    }

    func makeUIView(context: Context) -> PhoneZoomingScrollView {
        let view = PhoneZoomingScrollView(frame: CGRect(origin: .zero, size: size))
        view.delegate = context.coordinator
        context.coordinator.scrollView = view
        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator, action: #selector(PhoneNativeZoomScrollView.Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(FriendPhotoHoldRecognizer())
        return view
    }

    func updateUIView(_ view: PhoneZoomingScrollView, context: Context) {
        let coordinator: PhoneNativeZoomScrollView.Coordinator = context.coordinator
        coordinator.reduceMotion = reduceMotion
        let same: UIImage? = view.sharpImageView.image.flatMap { $0.cgImage === image ? $0 : nil }
        coordinator.configure(
            photoID: id, ramImage: nil, sharpImage: same ?? UIImage(cgImage: image), sharpVisible: true, viewportSize: size, animation: nil
        )
        if !isShown { coordinator.resetZoom(animated: false) }
    }
}
