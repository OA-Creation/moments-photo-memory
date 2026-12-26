import Foundation
import MomentsCore
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class ShareExtensionViewModel {
    var destination: ShareExtensionDestination = .default
    var memoryText = ""
    private var identity: ShareExtensionIdentity?
    var chapters: [ShareExtensionChapterSummary] = []
    var partnerDisplayName = ""
    private var providers: [NSItemProvider] = []
    private(set) var selection = ShareExtensionLoad(count: 0)
    var leadPreviewImage: UIImage?
    var expectedPhotoCount: Int { providers.count }
    var droppedOverflowCount = 0
    var isLoading = true
    var isSaving = false
    var isConfirmed = false
    var isShowingChapterPicker = false
    var errorKey: String?

    private var isReady: Bool { !isLoading && !isSaving && !isConfirmed }
    var canSubmit: Bool { isReady && selection.canSubmit }
    var canSubmitPartial: Bool { isReady && selection.canSubmitPartial }
    var canRetry: Bool { isReady && selection.canRetry }

    var partnerInitial: String? {
        let t = partnerDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.first.map(String.init)
    }

    func loadContext(from queue: ShareExtensionQueue?) {
        let snapshot = queue?.readContextSnapshot()
        identity = snapshot?.identity
        chapters = snapshot?.chapters ?? []
        partnerDisplayName = snapshot?.partnerDisplayName ?? ""
    }

    func loadImages(from providers: [NSItemProvider]) async {
        let clamped = ShareExtensionQueue.clampImages(providers)
        self.providers = clamped.kept
        droppedOverflowCount = clamped.droppedCount
        selection = ShareExtensionLoad(count: clamped.kept.count)
        await loadMissing()
    }

    func retry() async {
        guard canRetry else { return }
        await loadMissing()
    }

    private func loadMissing() async {
        isLoading = true
        errorKey = nil
        let batch = await Self.loadBatchOffMain(providers: providers, selection: selection)
        guard !Task.isCancelled else { return }
        selection = batch
        leadPreviewImage = batch.previewJPEG.flatMap(UIImage.init(data:))
        isLoading = false
        if providers.isEmpty { errorKey = "No photos found to save." }
    }

    nonisolated private static func loadBatchOffMain(
        providers: [NSItemProvider],
        selection: ShareExtensionLoad
    ) async -> ShareExtensionLoad {
        let towns = ShareExtensionImageProcessor.loadShippedOfflineTowns()
        let language = Locale.preferredLanguages.first ?? "en"
        var batch = selection
        await batch.fillMissing { index, needsPreview in
            guard let loaded = await ShareExtensionImageProcessor.load(
                provider: providers[index],
                needsPreview: needsPreview,
                towns: towns,
                preferredLanguage: language
            ) else { return nil }
            return (loaded.staged, loaded.previewJPEG)
        }
        return batch
    }

    @discardableResult
    func stageToInbox(using queue: ShareExtensionQueue, partial: Bool) -> Bool {
        guard partial ? canSubmitPartial : canSubmit else { return false }
        isSaving = true; errorKey = nil
        do {
            // Bind to what was displayed, even if the app republishes during image loading.
            guard let identity, identity.permits(destination, current: queue.readContextSnapshot()?.identity) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            _ = try queue.stageBatch(identity: identity, destination: destination, memoryText: memoryText, images: selection.images)
            isSaving = false; isConfirmed = true; return true
        } catch {
            isSaving = false; errorKey = "Could not save to Moments. Open Moments and try again."; return false
        }
    }
}

struct ShareExtensionView: View {
    @Bindable var viewModel: ShareExtensionViewModel
    let onCancel: () -> Void, onRetry: () -> Void, onSubmit: (_ partial: Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ZStack {
            Paper.canvas.ignoresSafeArea()
            VStack(spacing: 0) {
                headerBar
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        previewCard
                        if viewModel.canRetry { retrySection }
                        destinationSection; memoryField
                        if let key = viewModel.errorKey {
                            PaperStatus(.problem, String(localized: String.LocalizationValue(key), table: "Recent")).font(.footnote)
                        }
                        Text("Saved safely to temporary inbox; merges and syncs when you open Moments.", tableName: "Recent")
                            .font(.caption).foregroundStyle(Paper.muted).frame(maxWidth: .infinity, alignment: .center)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
            }
            .opacity(viewModel.isConfirmed ? 0.25 : 1)
            .animation(Motion.animation(Motion.fadeOut, reduceMotion: reduceMotion), value: viewModel.isConfirmed)

            if viewModel.isConfirmed {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Paper.positive)
                    Text("Saved to Moments", tableName: "Recent").font(.subheadline.weight(.medium)).foregroundStyle(Paper.ink)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Paper.raised, in: Capsule())
                .shadow(color: Paper.shadow.opacity(0.14), radius: 12, y: 4)
                .accessibilityElement(children: .combine)
                .transition(reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .foregroundStyle(Paper.ink).tint(Paper.accent)
        .animation(Motion.animation(Motion.pop, reduceMotion: reduceMotion), value: viewModel.isConfirmed)
    }

    private var headerBar: some View {
        HStack {
            Button(action: onCancel) { Text("Cancel").font(.body).foregroundStyle(Paper.muted) }
                .disabled(viewModel.isSaving || viewModel.isConfirmed)
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Image(systemName: "paperplane").font(.caption.weight(.semibold)).foregroundStyle(Paper.accent).accessibilityHidden(true)
                Text("Save to Moments", tableName: "Recent").font(PaperType.heading).foregroundStyle(Paper.ink)
            }
            Spacer(minLength: 8)
            Button { onSubmit(false) } label: {
                Group { if viewModel.destination.isSendAction { Text("Send") } else { Text("Keep", tableName: "Recent") } }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Paper.accent.opacity(viewModel.canSubmit ? 1 : 0.45), in: Capsule())
            }
            .disabled(!viewModel.canSubmit)
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
    }

    private var previewCard: some View {
        let shownCount = viewModel.isLoading ? viewModel.expectedPhotoCount : viewModel.selection.images.count
        return HStack(spacing: 12) {
            ZStack {
                if viewModel.isLoading {
                    WaitingIndicator().frame(width: 64, height: 48)
                } else if let lead = viewModel.leadPreviewImage {
                    Image(uiImage: lead).resizable().scaledToFill()
                        .frame(width: 64, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous).fill(Paper.well).frame(width: 64, height: 48)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if shownCount > 1 {
                    Text("\(shownCount)").font(.caption2.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Paper.ink.opacity(0.72), in: Capsule()).padding(4)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("\(shownCount) photos").font(.subheadline.weight(.semibold)).monospacedDigit()
                Text("Keeps capture date and place automatically", tableName: "Recent")
                    .font(.caption).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                if viewModel.droppedOverflowCount > 0 {
                    Text("Only the first 9 photos are included.", tableName: "Recent").font(.caption).foregroundStyle(Paper.accent)
                }
            }
            Spacer(minLength: 0)
        }
        .paperCard(cornerRadius: PaperRadius.card, padding: 12)
    }

    private var retrySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            PaperStatus(.problem, String(localized: "\(viewModel.selection.failedCount) photos haven’t loaded yet.", table: "Recent"))
                .font(.footnote).monospacedDigit()
            Button(action: onRetry) { Text("Try again", tableName: "Recent") }
                .buttonStyle(.borderedProminent)
            if viewModel.canSubmitPartial {
                let count = viewModel.selection.images.count
                Button { onSubmit(true) } label: {
                    if viewModel.destination.isSendAction {
                        Text("Send only the \(count) loaded photos", tableName: "Recent")
                    } else {
                        Text("Keep only the \(count) loaded photos", tableName: "Recent")
                    }
                }
                .buttonStyle(.bordered).monospacedDigit()
            }
        }
    }

    private var destinationSection: some View {
        let isChapter: Bool = { if case .chapter = viewModel.destination { return true }; return false }()
        return VStack(alignment: .leading, spacing: 10) {
            Text("Where to put this", tableName: "Recent").font(.footnote).foregroundStyle(Paper.muted)
            HStack(spacing: 8) {
                chip(selected: viewModel.destination == .dailyCouple) {
                    viewModel.destination = .dailyCouple; viewModel.isShowingChapterPicker = false
                } label: {
                    HStack(spacing: 6) {
                        if let initial = viewModel.partnerInitial {
                            Text(initial).font(.caption2.weight(.semibold)).foregroundStyle(.white)
                                .frame(width: 18, height: 18).background(Paper.partner, in: Circle())
                        }
                        Text("Daily · To us two", tableName: "Recent")
                    }
                }
                chip(selected: isChapter) { viewModel.isShowingChapterPicker.toggle() } label: {
                    HStack(spacing: 4) {
                        if case .chapter(_, let name) = viewModel.destination { Text(name).lineLimit(1) }
                        else { Text("Add to Chapter", tableName: "Recent") }
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                    }
                }
            }
            chip(selected: viewModel.destination == .onlyMe) {
                viewModel.destination = .onlyMe; viewModel.isShowingChapterPicker = false
            } label: { Text("Keep for now, not in a chapter", tableName: "Recent") }

            if viewModel.isShowingChapterPicker { chapterPickerList }
        }
    }

    private var chapterPickerList: some View {
        VStack(alignment: .leading, spacing: 6) {
            if viewModel.chapters.isEmpty {
                Text("Open Moments first to see your chapters here.", tableName: "Recent")
                    .font(.caption).foregroundStyle(Paper.muted).padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(viewModel.chapters) { chapter in
                            Button {
                                viewModel.destination = .chapter(id: chapter.id, name: chapter.name)
                                viewModel.isShowingChapterPicker = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(chapter.name).font(.subheadline.weight(.medium)).foregroundStyle(Paper.ink).lineLimit(1)
                                        if let range = chapter.dateRangeText { Text(range).font(.caption).foregroundStyle(Paper.muted) }
                                    }
                                    Spacer(minLength: 8)
                                    if chapter.isSharedWithPartner {
                                        Text("Shared chapter", tableName: "Recent").font(.caption2).foregroundStyle(Paper.partner)
                                    }
                                }
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
        .paperWell(cornerRadius: PaperRadius.group, padding: 10)
    }

    private func chip<Label: View>(selected: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> Label) -> some View {
        // At the largest text sizes a name takes several lines, whose corners would stick out of a capsule.
        let shape = dynamicTypeSize.isAccessibilitySize ? AnyShape(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous)) : AnyShape(Capsule())
        return Button(action: action) {
            label().multilineTextAlignment(.leading).font(.subheadline.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Paper.accent : Paper.ink)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(selected ? Paper.accent.opacity(0.14) : Paper.well, in: shape)
        }
        .buttonStyle(.plain)
    }

    private var memoryField: some View {
        TextField(String(localized: "Write a memory (optional)", table: "Recent"), text: $viewModel.memoryText, axis: .vertical)
            .font(PaperType.memory).lineLimit(3...6).padding(12)
            .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
            .shadow(color: Paper.shadow.opacity(0.05), radius: 2, y: 1)
    }
}
