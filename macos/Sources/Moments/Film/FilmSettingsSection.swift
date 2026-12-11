import AppKit
import MomentsCore
import SwiftUI
import UniformTypeIdentifiers

/// "Chapter films" in Settings, apart from AI organizing: which relay this
/// Mac draws films through and whether it is connected, inviting the
/// partner's Mac (owner only), letting that Mac's films start without the
/// owner's yes, and removing a device. Nothing here is set by hand: the
/// relay's address comes from an invite file. No counts are shown; when the
/// relay pauses itself only the owner sees why, with Resume.
struct FilmSettingsSection: View {
    private let studio = FilmStudio.shared
    private let director = FilmDirector.shared
    @State private var importing = false
    @State private var inviteProblem: String?
    @State private var inviteFile: URL?
    @State private var makingInvite = false
    @State private var removing: FilmRelayDevice?
    @State private var confirmDisconnect = false
    @State private var choosingInvite = false
    @State private var inviteAutoConfirm = false
    @State private var showingCharactersRedraw = false
    @State private var showingRelayInfo = false
    @State private var anchor = SharingPickerAnchor.Holder()

    /// Unified auto-confirm toggle title used in both the partner device row
    /// and the invite setup popover.
    @MainActor
    static func autoConfirmTitle(partnerName: String? = nil) -> String {
        String(format: String(localized: "Films %@ asks for start right away"), partnerName ?? FilmDirector.partnerName)
    }

    /// Unified auto-confirm toggle description used in both the partner device
    /// row and the invite setup popover.
    static var autoConfirmDetail: String {
        String(localized: "No need to confirm. You get a notification when one starts.")
    }

    /// Privacy and relay disclosure text, shown inline when linked and folded
    /// into the `?` help popover while unlinked so Settings stays slim.
    static var relayPrivacyExplanation: String {
        String(localized: "To make a chapter's film, its memories, replies, places, route, who is in each photo and smaller copies of its photos go through your relay to the AI model you choose. Never the originals, file names or face data. This Mac's key stays in its keychain.")
    }

    /// When unlinked, the 4-line privacy footer folds into the `?` popover.
    static func showsInlinePrivacyFooter(isLinked: Bool) -> Bool {
        isLinked
    }

    var body: some View {
        Section {
            if let link = studio.link {
                connected(link)
            } else {
                notConnected
            }
            if let inviteProblem {
                PaperStatus(.problem, inviteProblem)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.film.problem")
            }
        } header: {
            Text(String(localized: "Chapter Films"))
        } footer: {
            if Self.showsInlinePrivacyFooter(isLinked: studio.link != nil) {
                Text(Self.relayPrivacyExplanation)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
            }
        }
    }

    // MARK: Not connected

    private var notConnected: some View {
        withDialogs(
            LabeledContent(String(localized: "Relay")) {
                HStack(spacing: 8) {
                    Text(String(localized: "Not connected")).foregroundStyle(Paper.muted)
                    Button {
                        showingRelayInfo.toggle()
                    } label: {
                        Image(systemName: "questionmark.circle")
                            .foregroundStyle(Paper.muted)
                            .inlineIcon()
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "How Chapter Films relay works", defaultValue: "How Chapter Films relay works"))
                    .accessibilityLabel(String(localized: "How Chapter Films relay works", defaultValue: "How Chapter Films relay works"))
                    .accessibilityIdentifier("settings.film.relay.help")
                    .popover(isPresented: $showingRelayInfo, arrowEdge: .bottom) {
                        relayPrivacyPopover
                    }
                    if studio.isBusy { WaitingIndicator() }
                    Button(String(localized: "Import Invite…")) {
                        inviteProblem = nil
                        importing = true
                    }
                    .disabled(studio.isBusy)
                    .accessibilityIdentifier("settings.film.import")
                }
            }
            // A container, so the buttons in it keep their own identifiers.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings.film.relay")
        )
    }

    private var relayPrivacyPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Chapter Films"))
                .font(.headline)
                .foregroundStyle(Paper.ink)
            Text(Self.relayPrivacyExplanation)
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 320)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.film.relay.help.popover")
    }

    private func importInvite(_ url: URL) async {
        inviteProblem = await studio.join(inviteFile: url)
    }

    // MARK: Connected

    @ViewBuilder
    private func connected(_ link: FilmStudio.Link) -> some View {
        withDialogs(
            LabeledContent(String(localized: "Relay")) {
                Text(verbatim: link.relay.host ?? link.relay.absoluteString)
                    .foregroundStyle(Paper.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            // A container, so the buttons in it keep their own identifiers.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings.film.relay")
            .task { await studio.refresh() }
        )
        LabeledContent(String(localized: "Status")) { statusLine }
            .font(.callout)
        if studio.hasMultipleModels {
            LabeledContent(String(localized: "Default model")) {
                Picker(String(localized: "Default model"), selection: Binding(
                    get: { studio.effectiveModelID ?? "" },
                    set: { studio.selectModel($0.isEmpty ? nil : $0) }
                )) {
                    ForEach(studio.availableModels) { model in
                        Text(verbatim: model.label).tag(model.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("settings.film.model")
            }
        }
        if director.characters.approved || director.characters.waitingForYes || director.characterStage != nil {
            charactersRow
        }
        if link.isOwner {
            partnerRows
        }
        LabeledContent(String(localized: "This Mac")) {
            HStack(spacing: 8) {
                Text(link.isOwner ? String(localized: "Set up the relay") : String(localized: "Invited by your partner"))
                    .foregroundStyle(Paper.muted)
                    .accessibilityIdentifier(link.isOwner ? "settings.film.this-mac" : "settings.film.invited")
                Button(String(localized: "Disconnect…")) { confirmDisconnect = true }
                    .accessibilityIdentifier("settings.film.disconnect")
            }
        }
    }

    private var charactersRow: some View {
        let _ = director.revision
        let posterURL = director.characters.waitingForYes
            ? director.newCharacterPoster
            : director.approvedCharacterPoster
        return LabeledContent(String(localized: "Characters")) {
            HStack(spacing: 8) {
                if let image = ImageDecoding.image(at: posterURL) {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 48, height: 27)
                        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous))
                }
                if director.characterStage != nil {
                    let packingChars = director.packing.contains(FilmDirector.charactersID)
                    Text(
                        packingChars
                            ? FilmBannerCopy.characterPreparingDetail(progress: director.packProgress[FilmDirector.charactersID])
                            : String(localized: "Drawing…")
                    )
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    Button(packingChars ? String(localized: "Cancel") : String(localized: "Stop Waiting")) {
                        Task { await director.stopWaitingForCharacters() }
                    }
                    .accessibilityIdentifier("settings.film.characters.stop")
                } else if director.characters.waitingForYes {
                    Button(String(localized: "Look…")) {
                        showingCharactersRedraw = true
                    }
                    .accessibilityIdentifier("settings.film.characters.look")
                } else {
                    Button(String(localized: "Redraw…")) {
                        showingCharactersRedraw = true
                    }
                    .accessibilityIdentifier("settings.film.characters.redraw")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.film.characters")
    }

    @ViewBuilder
    private var statusLine: some View {
        if let problem = studio.problem {
            PaperStatus(.problem, FilmStudio.message(for: problem))
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.film.status")
        } else if let status = studio.status {
            // Only the owner hears that the relay paused itself; the
            // partner's Mac just says it is connected (maple, 12-06).
            if let pause = status.pause, status.isOwner {
                HStack(spacing: 8) {
                    PaperStatus(.problem, FilmStudio.pauseLine(pause))
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("settings.film.paused")
                    if pause.reason != "admin" {
                        Button(String(localized: "Resume")) { Task { await studio.resume() } }
                            .fixedSize()
                            .accessibilityIdentifier("settings.film.resume")
                    }
                }
            } else {
                PaperStatus(.done, String(localized: "Connected"))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.film.connected")
            }
        } else {
            WaitingIndicator()
                .accessibilityIdentifier("settings.film.status")
        }
    }

    /// The owner's rows: the partner's Mac (or Macs), and inviting one.
    @ViewBuilder
    private var partnerRows: some View {
        let others = studio.devices.filter { $0.id != studio.link?.deviceID && !$0.isOwner }
        ForEach(others) { device in
            LabeledContent(String(localized: "Partner's Mac")) {
                HStack(spacing: 8) {
                    Text(verbatim: device.name).foregroundStyle(Paper.muted).lineLimit(1)
                    Button(String(localized: "Remove…")) { removing = device }
                        .accessibilityIdentifier("settings.film.remove")
                }
            }
            Toggle(isOn: Binding(get: { device.autoConfirm }, set: { on in Task { await studio.setAutoConfirm(device, on) } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.autoConfirmTitle())
                    Text(Self.autoConfirmDetail)
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                }
            }
            .toggleStyle(.switch)
            .accessibilityIdentifier("settings.film.auto")
        }
        LabeledContent(others.isEmpty ? String(localized: "Partner's Mac") : "") {
            HStack(spacing: 8) {
                if let inviteFile {
                    Text(String(localized: "Valid for 24 hours, once"))
                        .foregroundStyle(Paper.muted)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.film.invite.valid")
                    ShareLink(item: inviteFile) {
                        Text(String(localized: "Send Invite…"))
                    }
                    .fixedSize()
                    .accessibilityIdentifier("settings.film.send-invite")
                } else {
                    if makingInvite { WaitingIndicator() }
                    Button(String(localized: "Invite Partner…")) { choosingInvite = true }
                        .disabled(makingInvite)
                        .accessibilityIdentifier("settings.film.invite")
                        .popover(isPresented: $choosingInvite, arrowEdge: .bottom) { invitePopover }
                }
            }
            .background(SharingPickerAnchor(holder: anchor))
        }
    }

    /// Asked before the invite is made: whether films from the Mac that
    /// joins with it start without the owner's yes.
    private var invitePopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "Invite Partner")).font(.headline)
            Text(String(localized: "Makes an invite file to send to your partner by AirDrop. Valid for 24 hours, once."))
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: $inviteAutoConfirm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.autoConfirmTitle())
                    Text(Self.autoConfirmDetail)
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                }
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("settings.film.invite.auto")
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(String(localized: "Cancel")) { choosingInvite = false }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Send Invite…")) {
                    choosingInvite = false
                    Task { await makeInvite() }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("settings.film.invite.make")
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func makeInvite() async {
        makingInvite = true
        defer { makingInvite = false }
        do {
            let file = try await studio.makeInviteFile(autoConfirm: inviteAutoConfirm)
            inviteFile = file
            inviteProblem = nil
            showSharePicker(file)
        } catch let error as FilmRelayError {
            inviteFile = nil
            inviteProblem = FilmStudio.message(for: error)
        } catch {
            inviteFile = nil
            inviteProblem = FilmStudio.message(for: FilmRelayError.badAnswer)
        }
    }

    /// Opens the share menu (AirDrop first) right away; the row keeps a
    /// Send Invite… button to send it again.
    private func showSharePicker(_ file: URL) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-MomentsUITesting") { return }
        #endif
        guard let view = anchor.view else { return }
        NSSharingServicePicker(items: [file]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    // MARK: Dialogs

    /// The file panel and confirmations hang off one row: a Form applies a
    /// Section's modifiers to each of its rows.
    private func withDialogs<Content: View>(_ content: Content) -> some View {
        content
            // Where "Open Settings…" from the Chapter Film setup popover leads.
            .id(SettingsJump.film)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                guard case .success(let url) = result else { return }
                Task { await importInvite(url) }
            }
            .sheet(isPresented: $showingCharactersRedraw) {
                FilmCharactersRedrawSheet { showingCharactersRedraw = false }
            }
            .confirmationDialog(
                removing.map { String(localized: "Remove “\($0.name)”?") } ?? "",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible,
                presenting: removing
            ) { device in
                Button(String(localized: "Remove Device"), role: .destructive) {
                    Task { await studio.remove(device) }
                }
                .accessibilityIdentifier("settings.film.remove.confirm")
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: { _ in
                Text(String(localized: "That Mac can no longer start films through your relay. Films it already has stay on it."))
            }
            .confirmationDialog(String(localized: "Disconnect this Mac?"), isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button(String(localized: "Disconnect"), role: .destructive) {
                    inviteFile = nil
                    studio.disconnect()
                }
                .accessibilityIdentifier("settings.film.disconnect.confirm")
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "This Mac forgets the relay and deletes its key. Films already made stay. To connect again, import a new invite."))
            }
    }
}

extension SettingsJump {
    static let film = "settings.section.film"
}
