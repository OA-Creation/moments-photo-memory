// not-high-risk: the Mac's film page; keeps nothing
import AppKit
import MomentsCore
import SwiftUI

/// The chapter page's "Film" button and the sheet behind it.
struct MacDrawnFilmButton: View {
    let trip: TimelineTrip
    let title: String
    @State private var isOpen = false

    var body: some View {
        Button {
            isOpen = true
        } label: {
            Label(String(localized: "Film"), systemImage: "play.rectangle")
        }
        .help(String(localized: "Make this chapter into a short animated film"))
        .accessibilityIdentifier("drawnFilm.button")
        .sheet(isPresented: $isOpen) {
            if let page = DrawnFilmDesk.shared.page(for: trip.id) {
                MacDrawnFilmSheet(page: page, title: title, quotes: DrawnFilmWords.quotes(from: trip, isShared: DrawnFilmWorkshop.isCertainlyShared(trip.id, sharing: SharingController.current)))
            }
        }
    }

    /// The way over the relay, from the "More" menu: its next panel, or its
    /// Settings section while this Mac is not linked to a relay.
    static func openRelayFilm(for chapterID: String, panel: Binding<FilmPanel?>, openSettings: () -> Void) {
        let director = FilmDirector.shared
        if director.studio.link != nil {
            panel.wrappedValue = FilmToolbarButton.nextPanel(stage: director.stage(for: chapterID), director: director)
        } else {
            SettingsJump.request(SettingsJump.film)
            openSettings()
        }
    }
}

/// One tap to start, watch while it is drawn, say a sentence to change it,
/// pick a look, save the video (the approved prototype, Mac side).
struct MacDrawnFilmSheet: View {
    let page: DrawnFilmPage
    let title: String
    let quotes: [String]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var size = CGSize(width: 860, height: 540)
    @State private var saveAnchor = MacDrawnFilmAnchor.Box()

    var body: some View {
        // A real container: on a Group, the change from one branch to the other
        // would count as the page going away.
        ZStack {
            if page.screen != nil { film } else { ask }
        }
        .onAppear { page.appear(reduceMotion: reduceMotion) }
        .onDisappear { page.leave() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in page.comeBack() }
        .onChange(of: page.status) { (old: DrawnFilmStatus, new: DrawnFilmStatus) in
            page.follow(from: old, to: new, reduceMotion: reduceMotion)
        }
        .onChange(of: page.handout?.id) { share() }
    }

    // MARK: Before the first film

    private var ask: some View {
        let obstacle: (title: String, text: String)? = page.offer.flatMap { DrawnFilmWords.obstacle($0.readiness) }
        return PaperSheet(obstacle?.title ?? DrawnFilmWords.askTitle(title)) {
            if let obstacle {
                Text(verbatim: obstacle.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("drawnFilm.obstacle")
            } else if let offer = page.offer {
                VStack(alignment: .leading, spacing: 12) {
                    if page.justConnected {
                        PaperStatus(.done, String(localized: "Connected. You won't need to do this again.", table: "Review"))
                    }
                    DrawnFilmAskRows(offer: offer)
                }
            } else {
                WaitingIndicator().frame(maxWidth: .infinity)
            }
        } footer: {
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("drawnFilm.close")
            if let offer = page.offer {
                if offer.readiness == .ready {
                    Button(String(localized: "Start Drawing", table: "Review")) { page.start() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("drawnFilm.start")
                } else if offer.readiness != .nothingToDraw {
                    Button(String(localized: "Open Settings…")) { openAISettings() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("drawnFilm.settings")
                }
            }
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .task { await page.ask() }
        // Back from the Settings window, with an AI connected or not.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task { await page.ask() }
        }
    }

    // MARK: The film

    private var film: some View {
        PaperSheet(title) {
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    DrawnFilmWindow(page: page, quotes: quotes, corner: PaperRadius.group)
                    DrawnFilmControls(page: page)
                    DrawnFilmStrip(page: page)
                }
                .layoutPriority(1)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        DrawnFilmWish(page: page)
                        Text("Look", tableName: "Review")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        DrawnFilmStyles(page: page)
                    }
                }
                .frame(width: sideWidth)
            }
        } footer: {
            // One row over the whole width, so that the line starts under the film.
            HStack(spacing: 10) {
                DrawnFilmLine(page: page)
                Spacer(minLength: 2)
                Button(String(localized: "Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("drawnFilm.close")
                if let screen = page.screen { actions(screen) }
            }
            .padding(.leading, -10) // the sheet's own gap before its footer
            .layoutPriority(1)
        }
        .frame(width: size.width, height: size.height)
        .onAppear { size = Self.roomInWindow() }
    }

    @ViewBuilder
    private func actions(_ screen: DrawnFilmScreen) -> some View {
        if screen.canStop {
            Button(String(localized: "Stop")) { page.stop() }
                .accessibilityIdentifier("drawnFilm.stop")
        }
        if screen.offersSettings {
            Button(String(localized: "Open Settings…")) { openAISettings() }
                .accessibilityIdentifier("drawnFilm.settings")
        }
        if screen.canResume {
            Button(String(localized: "Go On Drawing", table: "Review")) { page.resume() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("drawnFilm.resume")
        }
        DrawnFilmSaving(page: page) {
            Button(String(localized: "Stop")) { page.stopSaving() }
                .accessibilityIdentifier("drawnFilm.stopSaving")
        }
        if screen.canSave {
            // While saving these are words, not a disabled button, which is
            // too pale to read. The stack keeps the share menu's anchor.
            HStack {
                if page.isSaving {
                    Text(DrawnFilmWords.save(page.saving))
                        .foregroundStyle(Paper.muted)
                        .accessibilityIdentifier("drawnFilm.save")
                } else {
                    Button(DrawnFilmWords.save(page.saving)) { page.save(title: title) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("drawnFilm.save")
                }
            }
            .background { MacDrawnFilmAnchor(box: saveAnchor) }
        }
    }

    /// The prototype's share for the changes and looks; the film gets the rest
    /// and is then low enough to fill its column, down to the smallest sheet.
    private var sideWidth: CGFloat {
        ((size.width - 2 * PaperMetrics.sheetInset - 20) * 0.43).rounded()
    }

    /// As large as the prototype where the window has the room, and never
    /// larger than a 900 × 600 window can hold.
    private static func roomInWindow() -> CGSize {
        let window: CGSize = NSApp.mainWindow?.contentLayoutRect.size ?? CGSize(width: 900, height: 600)
        return CGSize(width: min(max(window.width - 40, 860), 1060), height: min(max(window.height - 40, 520), 620))
    }

    private func openAISettings() {
        SettingsJump.request(SettingsJump.ai)
        openSettings()
    }

    /// The system's share menu: a folder, AirDrop, Messages…
    private func share() {
        guard let video = page.handout else { return }
        page.handedOut(FilmVideoSaver.share(video.url, title: title, from: saveAnchor.view) ? nil : false)
    }
}

/// Where the share menu opens from.
private struct MacDrawnFilmAnchor: NSViewRepresentable {
    @MainActor
    final class Box {
        weak var view: NSView?
    }

    let box: Box

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { box.view = view }
}
