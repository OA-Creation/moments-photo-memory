// high-risk: sharing: the settings that invite the other person and choose what is shared
import AppKit
import CloudKit
import MomentsCore
import SwiftData
import SwiftUI

/// Sharing in settings: invite the other person, choose which trips are
/// shared, see how syncing is going, and stop sharing. Follows the approved
/// mock-up (handoff/sharing-mock-2026-11-26.html). Only sections: they sit
/// on the one settings page.
struct SharingSettingsSections: View {
    @Environment(SharingController.self) private var sharing
    /// Newest first. Chapters without a date, or with the same one, would
    /// change places from one launch to the next without the second part.
    static var tripOrder: [SortDescriptor<Trip>] { [SortDescriptor(\Trip.startDate, order: .reverse), SortDescriptor(\Trip.id)] }
    /// Without a library there is nothing to share (and no store to query).
    var hasStore = true

    var body: some View {
        if hasStore {
            Group {
                phaseSections
            }
            .onAppear { sharing.settingsOpened() }
        } else {
            // The library could not be opened: that, not iCloud, is why.
            Section(String(localized: "Sharing")) {
                SharingMessageRow(symbol: "externaldrive", title: String(localized: "The library isn't open"), identifier: "settings.sharing-no-library")
            }
        }
    }

    @ViewBuilder
    private var phaseSections: some View {
        switch sharing.phase {
        case .unavailable:
            Section(String(localized: "Sharing")) {
                SharingMessageRow(
                    symbol: "icloud.slash",
                    title: String(localized: "Sharing isn't available in this copy"),
                    detail: String(localized: "This copy of Moments is not signed for iCloud. Install the signed version to share with your partner.")
                )
            }
        case .checking:
            Section(String(localized: "Sharing")) {
                if let problem = sharing.accountProblem, problem != .restricted {
                    SharingMessageRow(
                        symbol: "icloud.slash",
                        title: String(localized: "Couldn't check your iCloud account"),
                        detail: accountProblemDetail(problem),
                        linkAction: (String(localized: "Check Again"), { sharing.checkAccountNow() }),
                        identifier: "settings.sharing-account",
                        detailIdentifier: "settings.sharing-account-detail",
                        linkIdentifier: "settings.sharing-check-again"
                    )
                } else {
                    WaitingLine()
                        .frame(maxWidth: .infinity)
                }
            }
        case .signedOut:
            Section(String(localized: "Sharing")) {
                if let another = sharing.libraryOfAnother {
                    SharingMessageRow(
                        symbol: "icloud",
                        title: String(localized: "Apple Account changed", table: "Settings"),
                        detail: anothersLibraryDetail(mayMove: another.mayMove),
                        action: another.mayMove ? (String(localized: "Use This Account", table: "Settings"), {
                            Task { await sharing.useLibraryWithThisAccount() }
                        }) : nil,
                        linkAction: (String(localized: "Check Again"), { sharing.checkAccountNow() }),
                        identifier: "settings.sharing-account",
                        detailIdentifier: "settings.sharing-account-detail",
                        linkIdentifier: "settings.sharing-check-again"
                    )
                } else if sharing.accountProblem == .restricted {
                    SharingMessageRow(
                        symbol: "icloud.slash",
                        title: String(localized: "iCloud is restricted on this Mac"),
                        detail: String(localized: "Screen Time or this Mac's management settings keep Moments from using iCloud, so sharing can't work here."),
                        linkAction: (String(localized: "Check Again"), { sharing.checkAccountNow() }),
                        identifier: "settings.sharing-account",
                        detailIdentifier: "settings.sharing-account-detail",
                        linkIdentifier: "settings.sharing-check-again"
                    )
                } else {
                    SharingMessageRow(
                        symbol: "icloud",
                        title: String(localized: "Sign in to iCloud first"),
                        detail: String(localized: "Shared memories are kept in your own iCloud, and only the two of you can see them. Sign in under System Settings > Apple Account, and this updates by itself when you come back here."),
                        action: (String(localized: "Open System Settings"), {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings") {
                                NSWorkspace.shared.open(url)
                            }
                        }),
                        linkAction: (String(localized: "Check Again"), { sharing.checkAccountNow() }),
                        identifier: "settings.sharing-account",
                        detailIdentifier: "settings.sharing-account-detail",
                        linkIdentifier: "settings.sharing-check-again"
                    )
                }
            }
        case .notShared, .invited, .shared:
            // Only reached with a store: the controller is configured with
            // the app's model container.
            SharingLibrarySections()
        }
    }

    private func anothersLibraryDetail(mayMove: Bool) -> String {
        let rests = String(localized: "This library is kept in another Apple Account’s iCloud, so syncing has paused and nothing went to the account signed in now. Switch back to the earlier account and it picks up by itself.", table: "Settings")
        guard mayMove else { return rests }
        return rests + "\n\n" + String(localized: "To stay with this account, you can move the library over: words, memories and small pictures are then kept in its iCloud. Once moved, this Mac can’t go back to syncing with the earlier account.", table: "Settings")
    }

    private func accountProblemDetail(_ problem: SharingAccountProblem) -> String {
        switch problem {
        case .offline:
            return String(localized: "No internet connection. Moments checks again by itself once this Mac is online.")
        case .busy:
            return String(localized: "iCloud is busy right now. Check again in a moment.")
        case .other, .restricted:
            return String(localized: "iCloud didn't answer. Check again in a moment.")
        }
    }
}

/// One row with an icon, a short title and an explanation.
private struct SharingMessageRow: View {
    let symbol: String
    let title: String
    var detail: String?
    var action: (String, () -> Void)?
    var linkAction: (String, () -> Void)?
    /// For UI tests: on the title, which is always its own element.
    var identifier: String?
    var detailIdentifier: String?
    var linkIdentifier: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.title2)
                .imageScale(.large)
                .foregroundStyle(Paper.accent)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .foregroundStyle(Paper.ink)
                    .accessibilityIdentifier(identifier ?? "")
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(detailIdentifier ?? "")
                }
                if action != nil || linkAction != nil {
                    HStack(spacing: 14) {
                        if let action {
                            Button(action.0, action: action.1)
                        }
                        if let linkAction {
                            Button(linkAction.0, action: linkAction.1)
                                .buttonStyle(.link)
                                .foregroundStyle(Paper.accent)
                                .accessibilityIdentifier(linkIdentifier ?? "")
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// The sections that list trips: invite, owner and partner.
private struct SharingLibrarySections: View {
    @Environment(SharingController.self) private var sharing
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(sort: SharingSettingsSections.tripOrder) private var trips: [Trip]
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""
    @State private var chosen: Set<String> = []
    @State private var showingAddTrips = false
    @State private var pendingUnshareAfterSheet: Trip?
    @State private var tripToUnshare: Trip?
    @State private var confirmStop = false
    @State private var confirmLeave = false
    /// The changes not sent yet when Leave was pressed: the question asks
    /// about them first.
    @State private var unsentBeforeLeaving = 0
    /// Leave was pressed and the changes not sent yet are being counted.
    @State private var countingUnsent = false
    @State private var anchor = SharingPickerAnchor.Holder()
    @State private var invitation: InvitationToSend?
    @State private var syncProgress = SharingSyncBatchProgress()
    @State private var syncFadeTask: Task<Void, Never>?
    @State private var cloudFootprintBytes: Int64?
    @State private var mediaCacheBudget: MediaCacheBudget = MediaCacheBudget.current()
    @State private var footprintRevision = 0

    private var partnerAutoSave: PartnerPhotosAutoSaveController {
        PartnerPhotosAutoSaveController.shared
    }

    var body: some View {
        switch sharing.phase {
        case .notShared:
            invitePage
        case .invited:
            ownerPage(waiting: true)
        case .shared(let isOwner):
            if isOwner { ownerPage(waiting: false) } else { partnerPage }
        default:
            EmptyView()
        }
    }

    /// Sheets and confirmations hang off the first row, so they are attached
    /// once however the sections are laid out.
    private func withDialogs<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                applyPendingPreselection()
                mediaCacheBudget = MediaCacheBudget.current()
                partnerAutoSave.refreshFromStore()
                // The rows are made anew with every phase: a card of an
                // invitation that ended must not come back with the next one.
                if !InvitationToSend.isOffered(in: sharing.phase) { invitation = nil }
                if let sample = InvitationToSend.uiTestSample { invitation = sample }
            }
            .sheet(item: Binding(
                get: { InvitationToSend.isOffered(in: sharing.phase) ? invitation : nil },
                set: { invitation = $0 }
            )) { (invitation: InvitationToSend) in InvitationCardSheet(invitation: invitation) }
            .onChange(of: sharing.preselectionRevision) { _, _ in
                applyPendingPreselection()
            }
            .task(id: footprintRefreshKey) {
                let bytes: Int64 = await SharingCloudFootprintNote.measureBytes()
                guard !Task.isCancelled else { return }
                cloudFootprintBytes = bytes
            }
            .sheet(isPresented: $showingAddTrips, onDismiss: {
                if let trip = pendingUnshareAfterSheet {
                    pendingUnshareAfterSheet = nil
                    tripToUnshare = trip
                }
            }) { addTripsSheet }
            .confirmationDialog(unshareTitle, isPresented: Binding(get: { tripToUnshare != nil }, set: { if !$0 { tripToUnshare = nil } })) {
                Button(String(localized: "Stop sharing this chapter"), role: .destructive) {
                    if let trip = tripToUnshare { sharing.setTrip(trip.id, shared: false) }
                    tripToUnshare = nil
                }
            } message: {
                Text(String(localized: "Your partner will no longer see this chapter's photos and memories. What your partner wrote stays on this Mac, and nothing of yours is deleted. You can share it again later."))
            }
            .confirmationDialog(String(localized: "Stop sharing with your partner?"), isPresented: $confirmStop) {
                Button(String(localized: "Stop sharing"), role: .destructive) { Task { await sharing.stopSharing() } }
            } message: {
                Text(String(localized: "Your partner is removed and every shared chapter disappears from their devices. What they wrote stays in your library, and your photos and memories are not deleted. To record together again, send a new invitation."))
            }
            // The title carries the count of changes not sent yet.
            .confirmationDialog(leaveTitle, isPresented: $confirmLeave, titleVisibility: .visible) {
                if unsentBeforeLeaving > 0 {
                    // What she wrote last reaches him only if it is sent
                    // first; leaving anyway says what it leaves out.
                    Button(String(localized: "Sync first, then leave")) { Task { await sharing.leave(sendingFirst: true) } }
                        .keyboardShortcut(.defaultAction)
                    Button(String(localized: "Leave anyway (these \(unsentBeforeLeaving) won't be sent)"), role: .destructive) {
                        Task { await sharing.leave() }
                    }
                } else {
                    Button(String(localized: "Leave"), role: .destructive) { Task { await sharing.leave() } }
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                if unsentBeforeLeaving > 0 {
                    Text(String(localized: "Sync first, then leave, so your partner gets the last things you wrote. Without a connection, you need to get online before you can leave."))
                } else {
                    Text(String(localized: "The shared chapters disappear from this Mac. What you wrote has already been synced and stays with your partner. Here it is saved as a text file, in the backup folder. To join again, ask for a new invitation."))
                }
            }
    }

    // MARK: Pages

    private var invitePage: some View {
        Group {
            if SharingSyncStatusCombiner.showsOwnSyncSection(isOwnZoneActive: sharing.isOwnZoneActive, own: sharing.ownSync) {
                syncSection(status: sharing.ownSync, includeShared: false, allowSyncNow: true)
            }
            Section {
                withDialogs(Text(String(localized: "Choose the chapters to share, then invite your partner. Once they join, they can see these chapters' photos and memories and keep writing. Chapters you don't choose stay private to your own devices. Originals are never uploaded, only a smaller preview."))
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true))
            } header: {
                Text(String(localized: "Record together"))
            }
            Section {
                if SharingChaptersCollapsePolicy.shouldCollapse(count: ownTrips.count) {
                    if let directTrip = directInviteTrip {
                        directSingleChapterRow(directTrip) {
                            showingAddTrips = true
                        }
                    } else {
                        collapsedChaptersRow(count: ownTrips.count) {
                            showingAddTrips = true
                        }
                    }
                } else {
                    if ownTrips.count > 1 {
                        chapterSelectionControls(showCount: false)
                    }
                    tripChecklist
                }
            } header: {
                Text(String(localized: "Chapters to share")) + Text(verbatim: " · ") + Text(String(localized: "\(chosenOwnTripIDs.count) chosen"))
            } footer: {
                HStack {
                    Text(String(localized: "You can add more from a chapter later."))
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                    Spacer()
                    inviteButton(title: String(localized: "Invite your partner…"))
                        .disabled(chosenOwnTripIDs.isEmpty || sharing.isInviting)
                }
            }
            authorNamesSection
            cacheBudgetSection
            errorSection
        }
    }

    private func ownerPage(waiting: Bool) -> some View {
        Group {
            Section(String(localized: "Recording together with")) {
                withDialogs(HStack(spacing: 10) {
                    avatar(waiting ? "?" : String(partnerName.prefix(1)), color: Paper.partner)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(waiting ? String(localized: "Invitation sent") : partnerName)
                        Text(waiting
                             ? String(localized: "Your partner joins by opening the link in Moments on their Mac or iPhone.")
                             : joinedDetail)
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                    }
                    Spacer()
                    pill(waiting ? String(localized: "Waiting") : String(localized: "Joined"), positive: !waiting)
                })
                if waiting {
                    HStack(spacing: 14) {
                        inviteButton(title: String(localized: "Send the invitation again…"))
                            .disabled(sharing.isExiting || sharing.isInviting)
                        Button(String(localized: "Withdraw invitation"), role: .destructive) { confirmStop = true }
                            .buttonStyle(.link)
                            .foregroundStyle(Paper.accent)
                            .disabled(sharing.isExiting || sharing.isInviting)
                    }
                }
            }
            syncSection(status: effectiveSyncStatus, includeShared: true, allowSyncNow: true)
            partnerPhotosAutoSaveSection
            Section {
                if SharingChaptersCollapsePolicy.shouldCollapse(count: sharedTrips.count) {
                    collapsedChaptersRow(count: sharedTrips.count) {
                        chosen = sharing.sharedTripIDs
                        showingAddTrips = true
                    }
                } else {
                    ForEach(sharedTrips) { trip in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(trip.effectiveName)
                                Text(tripDetail(trip)).font(.caption).foregroundStyle(Paper.muted)
                            }
                            Spacer()
                            Button(String(localized: "Stop sharing…")) { tripToUnshare = trip }
                                .buttonStyle(.link)
                                .foregroundStyle(Paper.accent)
                        }
                    }
                }
            } header: {
                Text(String(localized: "Shared chapters")) + Text(verbatim: " · \(sharedTrips.count)")
            } footer: {
                HStack {
                    if !SharingChaptersCollapsePolicy.shouldCollapse(count: sharedTrips.count) {
                        Button(String(localized: "Add chapters…")) {
                            chosen = sharing.sharedTripIDs
                            showingAddTrips = true
                        }
                        .accessibilityIdentifier("sharing.chapters.add")
                    }
                    Spacer()
                    Button(String(localized: "Stop sharing"), role: .destructive) { confirmStop = true }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
                        .disabled(sharing.isExiting || sharing.isInviting)
                }
            }
            authorNamesSection
            cacheBudgetSection
            errorSection
        }
    }

    private var partnerPage: some View {
        Group {
            Section(String(localized: "Recording together with")) {
                withDialogs(HStack(spacing: 10) {
                    avatar(String(partnerName.prefix(1)), color: Paper.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "\(partnerName) shares \(receivedTrips.count) chapters with you"))
                        Text(String(localized: "You can look at the photos, write your own memories, keep favorites and rename places. Memories someone else wrote are read-only."))
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    pill(String(localized: "Joined"), positive: true)
                })
            }
            syncSection(status: effectiveSyncStatus, includeShared: true, allowSyncNow: true)
            partnerPhotosAutoSaveSection
            Section {
                if SharingChaptersCollapsePolicy.shouldCollapse(count: receivedTrips.count) {
                    collapsedChaptersRow(count: receivedTrips.count) {
                        showingAddTrips = true
                    }
                } else {
                    ForEach(receivedTrips) { trip in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(trip.effectiveName)
                            Text(TripText.counts(trip.shownMedia) + " · " + String(localized: "previews")).font(.caption).foregroundStyle(Paper.muted)
                        }
                    }
                }
            } header: {
                Text(String(localized: "Chapters you received"))
            } footer: {
                HStack {
                    Text(String(localized: "The originals are on your partner's Mac; here you see smaller previews."))
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                    Spacer()
                    Button(String(localized: "Leave"), role: .destructive) { askToLeave() }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
                        .disabled(sharing.isExiting || countingUnsent)
                        .accessibilityIdentifier("sharing.leave")
                }
            }
            authorNamesSection
            cacheBudgetSection
            errorSection
        }
    }

    private var footprintRefreshKey: String {
        let phaseKey: String
        switch sharing.phase {
        case .notShared: phaseKey = "notShared"
        case .invited: phaseKey = "invited"
        case .shared(let isOwner): phaseKey = isOwner ? "owner" : "partner"
        default: phaseKey = "other"
        }
        let syncStamp: TimeInterval = effectiveSyncStatus.lastSync?.timeIntervalSinceReferenceDate ?? 0
        return "\(phaseKey)-\(syncStamp)-\(footprintRevision)"
    }

    private var partnerPhotosAutoSaveSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(
                    String(localized: "Save partner’s shared photos to Apple Photos"),
                    isOn: Binding(
                        get: { partnerAutoSave.isEnabled },
                        set: { partnerAutoSave.setEnabled($0) }
                    )
                )
                .accessibilityIdentifier(PartnerPhotosAutoSaveController.toggleAccessibilityIdentifier)

                if partnerAutoSave.isEnabled {
                    partnerPhotosStatusRow
                }
            }
        }
    }

    @ViewBuilder
    private var partnerPhotosStatusRow: some View {
        switch partnerAutoSave.permissionState {
        case .limited:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(localized: "Limited Apple Photos access is active. Already-saved AirDrop originals outside your selection can’t be matched automatically; allow Full Access in System Settings to avoid duplicates."))
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(PartnerPhotosAutoSaveController.permissionNoteAccessibilityIdentifier)
                Spacer(minLength: 8)
                Button(String(localized: "Open System Settings")) {
                    partnerAutoSave.openSystemPhotosSettings()
                }
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
                .font(.caption)
            }
        case .denied, .restricted:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(localized: "Moments needs Apple Photos access to save your partner’s shared photos. They remain visible inside Moments."))
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(PartnerPhotosAutoSaveController.permissionNoteAccessibilityIdentifier)
                Spacer(minLength: 8)
                Button(String(localized: "Open System Settings")) {
                    partnerAutoSave.openSystemPhotosSettings()
                }
                .buttonStyle(.link)
                .foregroundStyle(Paper.accent)
                .font(.caption)
            }
        case .authorized, .notDetermined:
            if partnerAutoSave.unsavedCount > 0 {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(
                        partnerAutoSave.backfillPausedForConditions
                            ? String(localized: "Waiting for Wi-Fi to save remaining photos.")
                            : String(localized: "\(partnerAutoSave.unsavedCount) shared photos waiting to save to Apple Photos.")
                    )
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(String(localized: "Save All Now")) {
                        partnerAutoSave.saveAllNow()
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.accent)
                    .font(.caption)
                    .disabled(partnerAutoSave.isRunningBackfill)
                    .accessibilityIdentifier(PartnerPhotosAutoSaveController.saveAllAccessibilityIdentifier)
                }
            }
        }
    }

    private var cacheBudgetSection: some View {
        Section {
            Picker(
                String(localized: "iCloud media cache limit"),
                selection: Binding(
                    get: { mediaCacheBudget },
                    set: { next in
                        mediaCacheBudget = next
                        PartnerPhotosAutoSaveController.applyCacheBudget(next)
                        footprintRevision &+= 1
                    }
                )
            ) {
                ForEach(MediaCacheBudget.allCases) { tier in
                    Text(PartnerPhotosAutoSaveController.cacheBudgetLabel(for: tier))
                        .tag(tier)
                }
            }
            .accessibilityIdentifier(PartnerPhotosAutoSaveController.cacheBudgetPickerAccessibilityIdentifier)
        } footer: {
            cloudFootprintFooter
        }
    }

    @ViewBuilder
    private var cloudFootprintFooter: some View {
        if let bytes = cloudFootprintBytes {
            Text(SharingCloudFootprintNote.caption(bytes: bytes))
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(SharingCloudFootprintNote.accessibilityIdentifier)
        }
    }

    private var authorNamesSection: some View {
        Section {
            LabeledContent(String(localized: "Your name")) {
                // A title would stand beside the typed name, as part of it;
                // an empty one still takes room in a form, so it is hidden.
                TextField("", text: $myName, prompt: Text(String(localized: "Me")))
                    .labelsHidden()
                    .accessibilityLabel(String(localized: "Your name"))
                    .textFieldStyle(.paper)
                    .frame(width: 220)
                    .accessibilityIdentifier("sharing.author.my-name")
            }
            LabeledContent(String(localized: "Your partner's name")) {
                TextField("", text: $storedPartnerName, prompt: Text(String(localized: "Partner")))
                    .labelsHidden()
                    .accessibilityLabel(String(localized: "Your partner's name"))
                    .textFieldStyle(.paper)
                    .frame(width: 220)
                    .accessibilityIdentifier("sharing.author.partner-name")
            }
        } header: {
            Text(String(localized: "Names"))
        } footer: {
            Text(String(localized: "Shown next to what you each write. Filled in automatically from People marked “Me” and “Sweetheart”, or type any name here.", table: "Settings"))
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func collapsedChaptersRow(count: Int, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(String(localized: "\(count) chapters"))
                .foregroundStyle(Paper.ink)
                .monospacedDigit()
            Spacer()
            Button(String(localized: "Manage…"), action: action)
                .accessibilityIdentifier("sharing.chapters.manage")
        }
        .accessibilityIdentifier("sharing.chapters.summary")
    }

    private func directSingleChapterRow(_ trip: Trip, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Selected: \(trip.effectiveName)", table: "Settings"))
                    .foregroundStyle(Paper.ink)
                    .accessibilityIdentifier("sharing.chapters.direct-selected")
                Text(tripDateLine(trip))
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
            }
            Spacer()
            Button(String(localized: "Change…"), action: action)
                .accessibilityIdentifier("sharing.chapters.manage")
        }
        .accessibilityIdentifier("sharing.chapters.summary")
    }

    private func chapterSelectionControls(showCount: Bool, lockedSharedIDs: Set<String> = []) -> some View {
        HStack(spacing: 12) {
            if showCount {
                Text(String(localized: "\(chosenOwnTripIDs.count) chosen"))
                    .font(.callout)
                    .foregroundStyle(Paper.muted)
                    .monospacedDigit()
                    .accessibilityIdentifier("sharing.chapters.chosen-count")
            }
            Spacer()
            Button(String(localized: "Select All")) {
                chosen = SharingChapterSelectionPresentation.selectAll(
                    ownTripIDs: ownTripIDs,
                    lockedSharedIDs: lockedSharedIDs
                )
            }
            .buttonStyle(.link)
            .foregroundStyle(Paper.accent)
            .disabled(!SharingChapterSelectionPresentation.canSelectAll(ownTripIDs: ownTripIDs, chosen: chosen))
            .accessibilityIdentifier("sharing.chapters.select-all")

            Button(String(localized: "Clear")) {
                chosen = SharingChapterSelectionPresentation.clearSelection(lockedSharedIDs: lockedSharedIDs)
            }
            .buttonStyle(.link)
            .foregroundStyle(Paper.accent)
            .disabled(!SharingChapterSelectionPresentation.canClear(
                ownTripIDs: ownTripIDs,
                chosen: chosen,
                lockedSharedIDs: lockedSharedIDs
            ))
            .accessibilityIdentifier("sharing.chapters.clear")
        }
    }

    @ViewBuilder
    private var addTripsSheet: some View {
        switch sharing.phase {
        case .shared(false):
            PaperSheet(String(localized: "Chapters you received")) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(receivedTrips) { trip in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(trip.effectiveName)
                                    .foregroundStyle(Paper.ink)
                                Text(TripText.counts(trip.shownMedia) + " · " + String(localized: "previews"))
                                    .font(.caption)
                                    .foregroundStyle(Paper.muted)
                            }
                            if trip.id != receivedTrips.last?.id {
                                Divider()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
                .frame(minHeight: 240, maxHeight: 360)
            } footer: {
                Button(String(localized: "Done")) { showingAddTrips = false }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .frame(width: 460)
        case .notShared:
            PaperSheet(String(localized: "Chapters to share")) {
                VStack(alignment: .leading, spacing: 10) {
                    if !ownTrips.isEmpty {
                        chapterSelectionControls(showCount: true)
                        Divider()
                    }
                    ScrollView { tripChecklist.padding(.vertical, 4) }
                        .frame(minHeight: 240, maxHeight: 360)
                }
            } footer: {
                Button(String(localized: "Done")) { showingAddTrips = false }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .frame(width: 460)
        default:
            let additions = SharingChapterSelectionPresentation.ownerChaptersToShare(
                ownTripIDs: ownTripIDs,
                alreadySharedIDs: sharing.sharedTripIDs,
                chosen: chosen
            )
            PaperSheet(String(localized: "Chapters to share")) {
                VStack(alignment: .leading, spacing: 10) {
                    if !ownTrips.isEmpty {
                        chapterSelectionControls(showCount: true, lockedSharedIDs: sharing.sharedTripIDs)
                        Divider()
                    }
                    ScrollView { ownerTripChecklist.padding(.vertical, 4) }
                        .frame(minHeight: 240, maxHeight: 360)
                }
            } footer: {
                Button(String(localized: "Cancel")) { showingAddTrips = false }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Share")) {
                    for tripID in additions {
                        sharing.setTrip(tripID, shared: true)
                    }
                    showingAddTrips = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(additions.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .frame(width: 460)
        }
    }

    // MARK: Pieces

    private func applyPendingPreselection() {
        let pending = sharing.consumePreselectedTripIDs()
        if !pending.isEmpty {
            chosen = pending
            if ShareableChapterRule.applicablePreselection(pending, shareableIDs: ownTripIDs).count < pending.count {
                MomentsLog.notice(.sharing, "share-preselection-not-shareable")
            }
        }
    }

    private var tripChecklist: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(ownTrips) { trip in
                Toggle(isOn: Binding(
                    get: { chosen.contains(trip.id) },
                    set: { on in if on { chosen.insert(trip.id) } else { chosen.remove(trip.id) } }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(trip.effectiveName)
                        Text(tripDateLine(trip)).font(.caption).foregroundStyle(Paper.muted)
                    }
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("sharing.trip.\(trip.id)")
            }
        }
    }

    /// Owner-mode checklist: already-shared chapters stay checked and require
    /// the existing destructive confirmation ("Stop sharing…") to unshare,
    /// while unshared own chapters can be checked or cleared freely.
    private var ownerTripChecklist: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(ownTrips) { trip in
                let isAlreadyShared = sharing.isShared(tripID: trip.id)
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { isAlreadyShared || chosen.contains(trip.id) },
                        set: { on in
                            guard !isAlreadyShared else { return }
                            if on { chosen.insert(trip.id) } else { chosen.remove(trip.id) }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(trip.effectiveName)
                            Text(tripDateLine(trip)).font(.caption).foregroundStyle(Paper.muted)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .disabled(isAlreadyShared)
                    .accessibilityIdentifier("sharing.trip.\(trip.id)")
                    if isAlreadyShared {
                        Spacer(minLength: 8)
                        Button(String(localized: "Stop sharing…")) {
                            pendingUnshareAfterSheet = trip
                            showingAddTrips = false
                        }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
                        .accessibilityIdentifier("sharing.trip.stop.\(trip.id)")
                    }
                }
            }
        }
    }

    private var effectiveSyncStatus: CloudSyncEngine.Status {
        SharingSyncStatusCombiner.combined(
            shared: sharing.sync,
            own: sharing.ownSync,
            includeShared: sharing.phase != .notShared
        )
    }

    private func syncSection(status: CloudSyncEngine.Status, includeShared: Bool, allowSyncNow: Bool) -> some View {
        Section(String(localized: "Sync")) {
            if let trouble = status.trouble, !status.needsUpdate, !status.storageFull {
                // What went wrong, in the app's own words: one that goes away
                // by itself with a clock and nothing to press, anything else
                // with "Send Diagnostics…" (docs/design/approved/sync-trouble.md).
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    RemovalWaitingLine(since: trouble == .offline ? status.removalsSince : nil) {
                        PaperStatus(trouble.clearsItself ? .waiting : .problem, troubleLine(trouble))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("sharing.sync-trouble")
                    }
                    Spacer(minLength: 0)
                    if !trouble.clearsItself {
                        SendDiagnosticsButton(hasStore: true, asLink: true)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(!status.needsUpdate && !status.storageFull ? Paper.positive : Paper.accent)
                            .frame(width: 7, height: 7)
                        Text(syncLine(for: status, includeShared: includeShared))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(status.needsUpdate ? "sharing.needs-update" : "")
                        Spacer()
                        if status.isSyncing {
                            WaitingLine()
                        } else if allowSyncNow, !status.needsUpdate {
                            Button(String(localized: "Sync now")) { sharing.syncNow() }
                                .buttonStyle(.link)
                                .foregroundStyle(Paper.accent)
                                .accessibilityIdentifier("sharing.sync-now")
                        }
                    }
                    if let fraction = syncProgress.fraction {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                            .tint(Paper.accent)
                            .animation(Motion.animation(Motion.quick, reduceMotion: reduceMotion), value: fraction)
                            .transition(.opacity)
                            .accessibilityIdentifier("sharing.sync-progress")
                    }
                }
            }
        }
        .onAppear { updateSyncProgress(status) }
        .onChange(of: status) { _, updated in updateSyncProgress(updated) }
        .onDisappear { syncFadeTask?.cancel() }
    }

    /// Tracks real multi-item sync progress (`docs/design/motion.md` §6.6):
    /// advances smoothly as `pendingCount` drains, holds at 100 % for 1 s on
    /// completion, then fades out with `Motion.fadeOut`.
    private func updateSyncProgress(_ status: CloudSyncEngine.Status) {
        let blocked = status.trouble != nil || status.storageFull || status.needsUpdate
        let previous = syncProgress
        var next = syncProgress
        let transition = next.update(isSyncing: status.isSyncing, pendingCount: status.pendingCount, blocked: blocked)
        if transition != .holdThenFadeOut {
            syncFadeTask?.cancel()
            syncFadeTask = nil
        }
        if previous.fraction == nil && next.fraction != nil {
            withAnimation(Motion.animation(Motion.fadeIn, reduceMotion: reduceMotion)) {
                syncProgress = next
            }
        } else if previous.fraction != nil && next.fraction == nil {
            withAnimation(Motion.animation(Motion.fadeOut, reduceMotion: reduceMotion)) {
                syncProgress = next
            }
        } else {
            syncProgress = next
        }
        if transition == .holdThenFadeOut {
            syncFadeTask?.cancel()
            syncFadeTask = Task {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                withAnimation(Motion.animation(Motion.fadeOut, reduceMotion: reduceMotion)) {
                    syncProgress.finishFadeOut()
                }
            }
        }
    }

    /// What the page says for a sync problem: what happened and what comes
    /// next, never CloudKit's own words (they go into diagnostics as codes).
    private func troubleLine(_ trouble: SyncTrouble) -> String {
        switch trouble {
        case .offline:
            return String(localized: "No internet connection. Changes are kept on this Mac and sync by themselves once it's online.")
        case .busy:
            return String(localized: "iCloud is busy right now. Moments tries again later.")
        case .signedOut:
            return String(localized: "This Mac is signed out of iCloud, so syncing stopped. Sign in and come back here, and it picks up by itself.")
        case .notSavedHere:
            return String(localized: "Some changes couldn't be saved on this Mac. Send diagnostics so the cause can be found.")
        case .other:
            return String(localized: "Something went wrong while syncing, and some changes may not have synced. Send diagnostics so the cause can be found.")
        }
    }

    @ViewBuilder
    private var errorSection: some View {
        if let error = sharing.lastError, let problem = sharing.exitProblem, problem != .refused {
            // Still in the share: no connection, or changes that could not
            // go first. Nothing to report; the person tries again.
            Section {
                PaperStatus(.problem, error)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sharing.exit-problem")
            }
        } else if let error = sharing.lastError {
            Section {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(error).font(.caption).foregroundStyle(Paper.accent)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    SendDiagnosticsButton(hasStore: true, asLink: true)
                        .font(.caption)
                }
            }
        }
    }

    private func inviteButton(title: String) -> some View {
        Button(title) {
            Task {
                // Sending the invitation again keeps the trips as they are now.
                let trips = sharing.phase == .notShared ? chosenOwnTripIDs : sharing.sharedTripIDs
                guard let link = await sharing.invitationLink(tripIDs: trips), sharing.phase == .invited else { return }
                if let card = InvitationCard.picture(for: link) {
                    invitation = InvitationToSend(link: link, card: card)
                    return
                }
                guard let view = anchor.view else { return }
                NSSharingServicePicker(items: [link]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
            }
        }
        .buttonStyle(.borderedProminent)
        .background(SharingPickerAnchor(holder: anchor))
        .accessibilityIdentifier("sharing.invite")
    }

    private func avatar(_ letter: String, color: Color) -> some View {
        Text(letter)
            .font(.callout.weight(.medium))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(Circle().fill(color))
    }

    private func pill(_ text: String, positive: Bool) -> some View {
        Text(text)
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .foregroundStyle(positive ? Paper.positive : Paper.accent)
            .background(Capsule().fill(Paper.well))
    }

    // MARK: Data

    /// Trips holding this person's own photos (a partner-only trip cannot be
    /// shared onward), by the rule the iPhone uses too.
    private var ownTrips: [Trip] {
        SharingChapterSelectionPresentation.shareableTrips(trips)
    }

    private var ownTripIDs: [String] {
        ownTrips.map(\.id)
    }

    private var chosenOwnTripIDs: Set<String> {
        SharingChapterSelectionPresentation.chosenOwnIDs(ownTripIDs: ownTripIDs, chosen: chosen)
    }

    private var directInviteTrip: Trip? {
        guard let tripID = SharingChapterSelectionPresentation.directSingleTripID(ownTripIDs: ownTripIDs, chosen: chosen) else {
            return nil
        }
        return ownTrips.first { $0.id == tripID }
    }

    private var sharedTrips: [Trip] {
        trips.filter { sharing.isShared(tripID: $0.id) }
    }

    private var receivedTrips: [Trip] {
        trips.filter { trip in trip.items.contains { !SyncModelCoding.isOwnPhoto($0) } }
    }

    private var partnerName: String {
        SharingChapterSelectionPresentation.resolvedPartnerDisplayName(
            stored: storedPartnerName,
            fallback: String(localized: "Your partner")
        )
    }

    private var joinedDetail: String {
        let count = sharedTrips.reduce(0) { total, trip in
            total + trip.items.reduce(0) { $0 + $1.memories.filter { $0.author == .partner }.count }
        }
        return String(localized: "Has written \(count) memories")
    }

    private func syncLine(for status: CloudSyncEngine.Status, includeShared: Bool) -> String {
        if status.needsUpdate {
            return String(localized: "Update Moments to keep syncing")
        }
        if status.storageFull {
            return String(localized: "iCloud storage is full. Changes are kept on this Mac and upload by themselves once there is space.")
        }
        // After a restore from a backup, until the whole zone has
        // been gone over again; the changes it queues meanwhile are part of it.
        if status.catchingUp {
            return includeShared
                ? String(localized: "Syncing everything with your partner again")
                : String(localized: "Syncing your library with iCloud again")
        }
        if status.pendingCount > 0 {
            return String(localized: "\(status.pendingCount) changes waiting to be sent")
        }
        if let last = status.lastSync {
            return String(localized: "Up to date · \(last.formatted(.relative(presentation: .named)))")
        }
        return String(localized: "Waiting for the first sync")
    }

    /// Leave asks first how many changes are not sent yet (counting the
    /// edits of the last moments), so the question can name them.
    private func askToLeave() {
        guard !countingUnsent else { return }
        countingUnsent = true
        Task {
            unsentBeforeLeaving = await sharing.unsentChanges()
            countingUnsent = false
            confirmLeave = true
        }
    }

    private var leaveTitle: String {
        unsentBeforeLeaving > 0
            ? String(localized: "\(unsentBeforeLeaving) changes haven't been sent yet")
            : String(localized: "Leave the share?")
    }

    private var unshareTitle: String {
        String(localized: "Stop sharing “\(tripToUnshare?.effectiveName ?? "")” with your partner?")
    }

    /// "October 10 – 12, 2026 · 80 photos · 6 videos", as the chapter's card
    /// writes its dates and counts.
    private func tripDateLine(_ trip: Trip) -> String {
        let counts: String = TripText.counts(trip.shownMedia)
        guard let days = TripText.days(trip) else { return counts }
        return ChapterDateRange.text(days, locale: locale) + " · " + counts
    }

    private func tripDetail(_ trip: Trip) -> String {
        let memories = trip.items.flatMap(\.memories)
        let mine = memories.filter { $0.author == .me }.count
        let theirs = memories.count - mine
        return TripText.counts(trip.shownMedia) + " · " + String(localized: "you \(mine) memories, your partner \(theirs)")
    }
}

/// An invisible view that the system sharing panel opens from.
struct SharingPickerAnchor: NSViewRepresentable {
    final class Holder {
        weak var view: NSView?
    }

    let holder: Holder

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        holder.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        holder.view = nsView
    }
}

/// Real progress of a multi-item sync pass (`pendingCount >= 2`): tracks the
/// peak pending count for the active pass so the linear bar fills as items
/// finish, holds at 1.0 when the pass drains to zero, and clears after the
/// fade-out pause. Single-item syncs and idle states stay quiet (`fraction == nil`).
struct SharingSyncBatchProgress: Equatable {
    enum Transition: Equatable {
        case none
        case holdThenFadeOut
    }

    static let minimumBatchSize = 2

    private(set) var batchTotal = 0
    private(set) var remaining = 0
    private(set) var showingCompletion = false

    var fraction: Double? {
        guard batchTotal >= Self.minimumBatchSize else { return nil }
        if showingCompletion { return 1 }
        let completed = max(0, batchTotal - remaining)
        return min(1, max(0, Double(completed) / Double(batchTotal)))
    }

    mutating func update(isSyncing: Bool, pendingCount: Int, blocked: Bool) -> Transition {
        guard !blocked else {
            reset()
            return .none
        }
        if isSyncing {
            if pendingCount >= Self.minimumBatchSize {
                showingCompletion = false
                batchTotal = max(batchTotal, pendingCount)
                remaining = pendingCount
            } else if batchTotal >= Self.minimumBatchSize {
                showingCompletion = false
                remaining = max(0, pendingCount)
            }
            return .none
        }
        if pendingCount == 0, batchTotal >= Self.minimumBatchSize {
            remaining = 0
            if !showingCompletion {
                showingCompletion = true
                return .holdThenFadeOut
            }
            return .none
        }
        if batchTotal >= Self.minimumBatchSize {
            remaining = max(0, pendingCount)
        }
        return .none
    }

    mutating func finishFadeOut() {
        reset()
    }

    mutating func reset() {
        batchTotal = 0
        remaining = 0
        showingCompletion = false
    }
}

/// Bounds inline chapter lists in Mac Sharing Settings (`<= 3` shown inline,
/// `> 3` collapsed into `"N chapters · Manage…"` opening the bounded sheet).
enum SharingChaptersCollapsePolicy {
    static let inlineLimit = 3

    static func shouldCollapse(count: Int) -> Bool {
        count > inlineLimit
    }
}

/// Pure selection and display-name helpers for Mac Sharing Settings:
/// Select All / Clear enablement, direct single-chapter invite detection
/// when collapsed, and live partner display-name resolution.
enum SharingChapterSelectionPresentation {
    /// The trips this person may offer to share: the shared
    /// `ShareableChapterRule`, fed with which of each trip's photos are theirs.
    static func shareableTrips(_ trips: [Trip]) -> [Trip] {
        let ids = Set(ShareableChapterRule.shareableIDs(trips, id: \.id) { trip in
            trip.items.map(SyncModelCoding.isOwnPhoto)
        })
        return trips.filter { ids.contains($0.id) }
    }

    static func chosenOwnIDs(ownTripIDs: [String], chosen: Set<String>) -> Set<String> {
        chosen.intersection(ownTripIDs)
    }

    static func canSelectAll(ownTripIDs: [String], chosen: Set<String>) -> Bool {
        guard !ownTripIDs.isEmpty else { return false }
        return chosenOwnIDs(ownTripIDs: ownTripIDs, chosen: chosen).count < Set(ownTripIDs).count
    }

    /// True when at least one removable (non-locked) own chapter is chosen.
    /// In owner mode, already-shared chapters are passed as `lockedSharedIDs`
    /// so Clear only clears newly added picks and never silently unshares.
    static func canClear(ownTripIDs: [String], chosen: Set<String>, lockedSharedIDs: Set<String> = []) -> Bool {
        !chosenOwnIDs(ownTripIDs: ownTripIDs, chosen: chosen).subtracting(lockedSharedIDs).isEmpty
    }

    /// Selects all own chapters while preserving any already-shared IDs in
    /// `lockedSharedIDs` (even if one is not currently in `ownTripIDs`).
    static func selectAll(ownTripIDs: [String], lockedSharedIDs: Set<String> = []) -> Set<String> {
        Set(ownTripIDs).union(lockedSharedIDs)
    }

    /// Clears all non-locked picks while preserving already-shared IDs.
    static func clearSelection(lockedSharedIDs: Set<String> = []) -> Set<String> {
        lockedSharedIDs
    }

    /// Computes only the newly added own chapter IDs to pass to
    /// `setTrip(_, shared: true)` in owner mode. Never returns removals and
    /// never includes non-own trip IDs.
    static func ownerChaptersToShare(
        ownTripIDs: [String],
        alreadySharedIDs: Set<String>,
        chosen: Set<String>
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in ownTripIDs {
            guard chosen.contains(id), !alreadySharedIDs.contains(id), seen.insert(id).inserted else { continue }
            result.append(id)
        }
        return result
    }

    /// Returns the single chosen own chapter ID when exactly one own chapter is
    /// selected, allowing a direct single-chapter invite without opening the
    /// collapsed chapter picker sheet.
    static func directSingleTripID(ownTripIDs: [String], chosen: Set<String>) -> String? {
        let selected = chosenOwnIDs(ownTripIDs: ownTripIDs, chosen: chosen)
        guard selected.count == 1 else { return nil }
        return ownTripIDs.first { selected.contains($0) }
    }

    static func resolvedPartnerDisplayName(stored: String, fallback: String) -> String {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }
}

/// Combines `moments-shared` and `moments-own` status for Mac Sharing Settings
/// so own-library iCloud sync is visible even before partner sharing is set up,
/// and severe own-zone problems are never masked while sharing is active.
enum SharingSyncStatusCombiner {
    static func combined(
        shared: CloudSyncEngine.Status,
        own: CloudSyncEngine.Status,
        includeShared: Bool
    ) -> CloudSyncEngine.Status {
        guard includeShared else { return own }
        var merged = CloudSyncEngine.Status()
        merged.isSyncing = shared.isSyncing || own.isSyncing
        merged.pendingCount = shared.pendingCount + own.pendingCount
        merged.removalsSince = shared.removalsSince
        merged.pendingMemoryIDs = shared.pendingMemoryIDs.union(own.pendingMemoryIDs)
        merged.storageFull = shared.storageFull || own.storageFull
        merged.needsUpdate = shared.needsUpdate || own.needsUpdate
        merged.catchingUp = shared.catchingUp || own.catchingUp
        switch (shared.lastSync, own.lastSync) {
        case let (a?, b?): merged.lastSync = max(a, b)
        case let (a?, nil): merged.lastSync = a
        case let (nil, b?): merged.lastSync = b
        case (nil, nil): merged.lastSync = nil
        }
        switch (shared.trouble, own.trouble) {
        case let (a?, b?): merged.trouble = max(a, b)
        case let (a?, nil): merged.trouble = a
        case let (nil, b?): merged.trouble = b
        case (nil, nil): merged.trouble = nil
        }
        return merged
    }

    static func showsOwnSyncSection(isOwnZoneActive: Bool, own: CloudSyncEngine.Status) -> Bool {
        isOwnZoneActive
            || own.isSyncing
            || own.lastSync != nil
            || own.pendingCount > 0
            || own.trouble != nil
            || own.storageFull
            || own.needsUpdate
    }
}

/// Formats and measures the calm C-14 iCloud sync cache caption shown at the
/// bottom of Mac Sharing Settings without touching real user storage in tests.
enum SharingCloudFootprintNote {
    static let accessibilityIdentifier = "sharing.cloud-footprint"

    static func caption(bytes: Int64) -> String {
        let size: String = CloudSyncFootprint.formattedSize(bytes: bytes)
        return String(
            localized: "Moments iCloud sync cache: \(size) · Full-resolution originals stay in Apple iCloud Photos on demand and are never duplicated."
        )
    }

    static func measureBytes(
        storeFolder: URL? = nil,
        isTestProcess: Bool = AppIdentityMigration.isTestProcess
    ) async -> Int64 {
        if let storeFolder {
            return await Task.detached(priority: .utility) {
                CloudSyncFootprint.totalBytes(storeFolder: storeFolder)
            }.value
        }
        guard !isTestProcess else { return 0 }
        let defaultFolder: URL = MomentsPersistence.defaultStoreFolder()
        return await Task.detached(priority: .utility) {
            CloudSyncFootprint.totalBytes(storeFolder: defaultFolder)
        }.value
    }
}
