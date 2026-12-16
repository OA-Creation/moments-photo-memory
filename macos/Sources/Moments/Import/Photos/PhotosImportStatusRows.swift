import MomentsCore
import SwiftUI

/// Apple Photos in the window's import status bar: an import the person
/// started, how it ended once the import sheet is closed (also an automatic
/// one that was stopped or failed), new photos found in Photos that wait for
/// a click (also those added while Moments was closed), photos deleted in
/// Photos, and photos found again after the library moved to another Mac.
/// Each line uses the folder import's own row style. New photos Moments adds
/// by itself show in `AutomaticPhotosImportBar` instead.
struct PhotosImportStatusRows: View {
    @Environment(PhotosImportController.self) private var photos
    @Environment(SelectionModel.self) private var selection

    /// Whether there is anything to show, so an empty bar takes no room.
    /// New photos Moments adds by itself are not shown here but in
    /// `AutomaticPhotosImportBar`.
    static func hasContent(_ photos: PhotosImportController) -> Bool {
        showsProgress(photos)
            || photos.statusResult != nil
            || showsNewPhotos(photos)
            || photos.showsMissingNotice
            || photos.relinkedCount > 0
    }

    /// An import the person started; one Moments started by itself floats
    /// over the photos instead, and any line from before stays meanwhile.
    private static func showsProgress(_ photos: PhotosImportController) -> Bool {
        photos.state == .importing && !photos.isAutomaticImport
    }

    /// New photos wait for a click only when they do not come in by
    /// themselves (turned off in the import sheet, or an automatic import
    /// was stopped).
    private static func showsNewPhotos(_ photos: PhotosImportController) -> Bool {
        !photos.pendingNewAssetIdentifiers.isEmpty && !photos.isRunning && !photos.addsNewPhotosByItself
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if Self.showsProgress(photos) {
                row {
                    if let fraction = photos.progress.fraction {
                        ProgressView(value: fraction)
                            .frame(width: 120)
                    } else {
                        WaitingLine()
                    }
                    Text(photos.progress.message)
                        .lineLimit(1)
                    Text("\(photos.progress.completed)/\(photos.progress.total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Paper.muted)
                    Button("Cancel") { photos.cancel() }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("photosImport.cancel")
                }
                .accessibilityIdentifier("photosImport.progress")
            } else if let result = photos.statusResult {
                switch result {
                case .finished(let importedCount, let skippedCount):
                    let text: String = Self.finishedText(importedCount: importedCount, skippedCount: skippedCount, joined: photos.joinedResult)
                    HStack(spacing: 10) {
                        PaperStatus(.done, text)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(text)
                        if !photos.joinedResult.isEmpty {
                            // Photos that went into chapters already in Moments
                            // go back to chapters of their own.
                            Button("Undo") { photos.undoJoins() }
                                .buttonStyle(.borderless)
                                .help(String(localized: "Put these photos back in chapters of their own"))
                                .accessibilityIdentifier("photosImport.undoJoins")
                        }
                        if importedCount > 0, !photos.importedItemIDsResult.isEmpty {
                            Button("View") {
                                selection.showInLibrary(photos.importedItemIDsResult, title: String(localized: "Apple Photos"))
                            }
                            .buttonStyle(.borderless)
                            .help(String(localized: "Show the imported photos"))
                            .accessibilityIdentifier("photosImport.result.view")
                        }
                        closeButton("photosImport.result.close") { photos.dismissResult() }
                    }
                    .font(.caption)
                    .onHover { photos.statusResultIsHovered = $0 }
                    .onDisappear { photos.statusResultIsHovered = false }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("photosImport.result")
                case .cancelled(let message):
                    row {
                        Text(message)
                            .lineLimit(1)
                        // Not while Moments adds new photos by itself.
                        Button("Resume") { photos.retry() }
                            .buttonStyle(.borderless)
                            .disabled(photos.isRunning)
                            .accessibilityIdentifier("photosImport.resume")
                        closeButton("photosImport.result.close") { photos.dismissResult() }
                    }
                    .accessibilityIdentifier("photosImport.result")
                case .failed(let message):
                    row {
                        PaperStatus(.problem, message)
                            .lineLimit(2)
                            .help(message)
                        Button("Try Again") { photos.retry() }
                            .buttonStyle(.borderless)
                            .disabled(photos.isRunning)
                            .accessibilityIdentifier("photosImport.retry")
                        closeButton("photosImport.result.close") { photos.dismissResult() }
                    }
                    .accessibilityIdentifier("photosImport.result")
                }
            }
            if Self.showsNewPhotos(photos) {
                row {
                    Text(String(localized: "\(photos.pendingNewAssetIdentifiers.count) new photos in Apple Photos"))
                        .monospacedDigit()
                        .lineLimit(1)
                    Button("Import new photos") { photos.importPendingChanges() }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("photosImport.importNew")
                }
                .accessibilityIdentifier("photosImport.newPhotos")
            }
            if photos.showsMissingNotice {
                row {
                    Text(String(localized: "\(photos.missingAssetCount) photos are no longer in Apple Photos"))
                        .monospacedDigit()
                        .lineLimit(1)
                    closeButton("photosImport.missing.close") { photos.dismissMissingNotice() }
                }
                .accessibilityIdentifier("photosImport.missing")
            }
            if photos.relinkedCount > 0 {
                row {
                    Text(String(localized: "Found \(photos.relinkedCount) photos again in Apple Photos"))
                        .monospacedDigit()
                        .lineLimit(1)
                    closeButton("photosImport.relinked.close") { photos.dismissRelinked() }
                }
                .accessibilityIdentifier("photosImport.relinked")
            }
        }
    }

    /// "186 imported · 3 already present", then the photos that went into
    /// chapters already in Moments: "· 120 joined “Kyoto”" (review item 16).
    static func finishedText(importedCount: Int, skippedCount: Int, joined: [SameTripJoin.Joined]) -> String {
        let text: String = String(localized: "\(importedCount) imported · \(skippedCount) already present")
        guard let part = FolderImportStatusRows.joinedPart(joined, ofThem: false) else { return text }
        return text + " · " + part
    }

    /// One line: the Apple Photos mark, then what it says.
    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle")
                .foregroundStyle(Paper.muted)
                .accessibilityHidden(true)
            content()
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
    }

    private func closeButton(_ identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .imageScale(.small)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Paper.muted)
        .help(String(localized: "Close"))
        .accessibilityLabel(String(localized: "Close"))
        .accessibilityIdentifier(identifier)
    }
}

/// New photos Moments adds from Apple Photos by itself: one line floating
/// over the bottom of the page while they come in, then how many came in,
/// gone by itself. It floats rather than taking a row above the photos: a
/// row that comes and goes by itself would move the photos under the
/// person's eyes, and each time lay the whole Library out again (seconds
/// with 50,000 photos). It only says what happens: clicks go through to the
/// photos under it (a button over the Library does not reliably get them,
/// see `CorrectionUndoBar`). The import sheet's Cancel stops it; a stopped
/// or failed one stays in the status rows, with its Resume or Try Again.
struct AutomaticPhotosImportBar: View {
    @Environment(PhotosImportController.self) private var photos
    @Environment(SelectionModel.self) private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func showsResult(_ photos: PhotosImportController) -> Bool {
        photos.isAutomaticImport && photos.showsResult && photos.state == .finished
    }

    private enum Line: Equatable {
        case adding(Int)
        case added(Int)
    }

    private var line: Line? {
        if photos.isAutomaticImport, photos.state == .importing { return .adding(photos.automaticImportCount) }
        if Self.showsResult(photos), let summary = photos.summary { return .added(summary.importedCount) }
        return nil
    }

    /// The undo bars sit where this one does: it moves up over them.
    private var undoBarShows: Bool {
        selection.lastCorrection != nil || selection.lastDeletion != nil
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if let line {
                capsule(line)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, undoBarShows ? 62 : 18)
        .allowsHitTesting(false)
        // With reduced motion it fades in and out in place.
        .animation(reduceMotion ? Motion.fadeIn : Motion.quick, value: line == nil)
        .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: undoBarShows)
    }

    private func capsule(_ line: Line) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle")
                .foregroundStyle(Paper.muted)
                .accessibilityHidden(true)
            switch line {
            case .adding(let count):
                if let fraction = photos.progress.fraction {
                    ProgressView(value: fraction)
                        .frame(width: 80)
                }
                Text(String(localized: "Adding \(count) new photos from Apple Photos"))
                    .monospacedDigit()
                    .lineLimit(1)
            case .added(let count):
                Text(String(localized: "Added \(count) new photos"))
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .font(.callout)
        .foregroundStyle(Paper.ink)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Paper.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(Paper.shadow.opacity(0.08)))
        .shadow(color: Paper.shadow.opacity(0.12), radius: 8, y: 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("photosImport.automaticLine")
    }
}
