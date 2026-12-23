import MomentsCore
import SwiftUI
import UIKit

/// The "Film" button on a chapter's cover and the page behind it.
struct PhoneDrawnFilmButton: View {
    let chapter: TimelineTrip
    let title: String
    let onOpenAISettings: (@MainActor () -> Void)?
    @State private var isOpen = false
    @State private var settingsHandoff = PhoneSlideshowSettingsHandoff()

    var body: some View {
        if let page = DrawnFilmDesk.shared.page(for: chapter.id) {
            PhoneGlassButton("Film", symbol: "play.rectangle", glass: .onPhoto) { isOpen = true }
                .accessibilityIdentifier("chapter.drawnFilm")
                .fullScreenCover(isPresented: $isOpen, onDismiss: {
                    settingsHandoff.consumeOnDismiss { onOpenAISettings?() }
                }) {
                    PhoneDrawnFilmPage(page: page, title: title, quotes: DrawnFilmWords.quotes(from: chapter)) {
                        settingsHandoff.requestOpen { isOpen = false }
                    }
                }
        }
    }
}

/// One tap to start, watch while it is drawn, say a sentence to change it,
/// pick a look, save the video (the approved prototype, iPhone side).
struct PhoneDrawnFilmPage: View {
    let page: DrawnFilmPage
    let title: String
    let quotes: [String]
    let openAISettings: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sharing: PhoneDrawnFilmShare?

    var body: some View {
        PhoneNavigationSheet {
            Group {
                if page.screen != nil { film } else { ask }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .accessibilityIdentifier("drawnFilm.close")
                }
            }
        }
        .phoneSheetFillsScreen()
        .onAppear { page.appear(reduceMotion: reduceMotion) }
        .onDisappear { page.leave() }
        .onChange(of: scenePhase) { (_: ScenePhase, phase: ScenePhase) in
            if phase == .active { page.comeBack() } else if phase == .background { page.pause() }
        }
        .onChange(of: page.status) { (old: DrawnFilmStatus, new: DrawnFilmStatus) in
            page.follow(from: old, to: new, reduceMotion: reduceMotion)
        }
        .sheet(item: $sharing) { (share: PhoneDrawnFilmShare) in
            PhoneDrawnFilmShareSheet(share: share) { sharing = nil }
                .presentationDetents([.medium, .large])
                .onDisappear { share.finish(false) }
        }
    }

    // MARK: Before the first film

    private var ask: some View {
        PhoneSheetPage {
            if let offer = page.offer {
                if let obstacle = DrawnFilmWords.obstacle(offer.readiness) {
                    PhoneNotice(obstacle.title, symbol: "sparkles", message: Text(verbatim: obstacle.text)) {
                        if offer.readiness != .nothingToDraw {
                            PhoneActionButton("Open Settings…", size: .small, action: openAISettings)
                                .accessibilityIdentifier("drawnFilm.settings")
                        }
                    }
                    .accessibilityIdentifier("drawnFilm.obstacle")
                } else {
                    VStack(alignment: .leading, spacing: 20) {
                        if page.justConnected {
                            Text("Connected. You won't need to do this again.", tableName: "Review")
                                .foregroundStyle(Paper.positive)
                        }
                        DrawnFilmAskRows(offer: offer)
                        PhoneActionButton(String(localized: "Start Drawing", table: "Review")) { page.start() }
                            .accessibilityIdentifier("drawnFilm.start")
                    }
                }
            } else {
                WaitingIndicator().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(DrawnFilmWords.askTitle(title))
        .task { await page.ask() }
    }

    // MARK: The film

    private var film: some View {
        PhoneSheetPage {
            VStack(alignment: .leading, spacing: 12) {
                DrawnFilmStage(page: page, quotes: quotes, corner: PhoneRadius.thumbnail)
                DrawnFilmControls(page: page)
                DrawnFilmStrip(page: page)
                DrawnFilmWish(page: page)
                Text("Look", tableName: "Review")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                DrawnFilmStyles(page: page)
            }
        }
        .navigationTitle(title)
        .safeAreaInset(edge: .bottom) { foot }
    }

    @ViewBuilder
    private var foot: some View {
        if let screen = page.screen {
            VStack(alignment: .leading, spacing: 8) {
                DrawnFilmLine(page: page)
                HStack(spacing: 8) {
                    if screen.canStop {
                        PhoneActionButton("Stop", kind: .plain, size: .small) { page.stop() }
                            .accessibilityIdentifier("drawnFilm.stop")
                    }
                    if screen.offersSettings {
                        PhoneActionButton("Open Settings…", kind: .plain, size: .small, action: openAISettings)
                            .accessibilityIdentifier("drawnFilm.settings")
                    }
                    if screen.canResume {
                        PhoneActionButton(String(localized: "Go On Drawing", table: "Review"), size: .small) { page.resume() }
                            .accessibilityIdentifier("drawnFilm.resume")
                    }
                    if screen.canSave {
                        PhoneActionButton(DrawnFilmWords.save(page.saving), kind: screen.canResume ? .plain : .prominent, size: .small) { save() }
                            .disabled(page.isSaving)
                            .accessibilityIdentifier("drawnFilm.save")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, PhoneMetrics.screenInset)
            .padding(.vertical, 10)
            .background(Paper.raised)
        }
    }

    private func save() {
        Task {
            await page.save { (file: URL) in
                guard page.isShowing else { return nil }
                let named: URL = try DrawnFilmWords.named(file, title: title)
                return await withCheckedContinuation { (answer: CheckedContinuation<Bool?, Never>) in
                    sharing = PhoneDrawnFilmShare(url: named, answer: answer)
                }
            }
        }
    }
}

/// A finished video on its way out through the system's share sheet, which
/// saves to Photos or sends it. Answers exactly once.
@MainActor
private final class PhoneDrawnFilmShare: Identifiable {
    let url: URL
    private var answer: CheckedContinuation<Bool?, Never>?

    init(url: URL, answer: CheckedContinuation<Bool?, Never>) {
        self.url = url
        self.answer = answer
    }

    func finish(_ kept: Bool) {
        guard let answer else { return }
        self.answer = nil
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        answer.resume(returning: kept ? true : nil)
    }
}

private struct PhoneDrawnFilmShareSheet: UIViewControllerRepresentable {
    let share: PhoneDrawnFilmShare
    let close: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: [share.url], applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, completed, _, _ in
            Task { @MainActor in
                share.finish(completed)
                close()
            }
        }
        return sheet
    }

    func updateUIViewController(_ sheet: UIActivityViewController, context: Context) {}
}
