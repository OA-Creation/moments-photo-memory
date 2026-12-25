import MomentsCore
import SwiftUI

/// Settings › Sharing management subpage (P-PhoneShare PS-4):
/// partner/invitation status, shared/received chapter lists, single-chapter unshare,
/// withdraw invitation, stop sharing, and partner leave (unsent counts + offline block).
struct PhoneSharingManageView: View {
    @Environment(PhoneStatus.self) private var status
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneActions.self) private var actions: PhoneActions?
    @Environment(PhoneThumbnails.self) private var thumbnails: PhoneThumbnails?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @AppStorage(AuthorNames.partnerNameKey) private var storedPartnerName = ""
    var preselectedTripID: String? = nil
    var partnerFace: Image? = nil
    var lastSync: Date? = nil
    var storageFull = false
    var syncError: String? = nil
    var isSyncing = false
    var onSyncNow: (() -> Void)? = nil
    var onOpenDiagnostics: (() -> Void)? = nil
    @State private var chapterToUnshare: ChapterCard?
    @State private var confirmStop = false
    @State private var confirmLeave = false
    @State private var unsentBeforeLeaving = 0
    @State private var countingUnsent = false
    @State private var isTriggeringExit = false
    @State private var isChapterListExpanded = false
    @State private var selectedTripIDs: Set<String> = []
    @State private var didSeedPreselection = false
    @State private var isShowingChapterPicker = false
    @State private var partnerAccount = ""
    @FocusState private var isTypingPartnerAccount: Bool
    static let pageAccessibilityIdentifier = "settings.sharing.page"

    private var isExitBusy: Bool { status.isExiting || isTriggeringExit }
    private var isInviting: Bool { status.isPreparingInvitation }
    private var ownChapters: [ChapterCard] {
        shelf.cards.filter { PhoneShareChapterOwnership.isOwnChapter($0, shelf: shelf, actions: actions) }
    }

    static func resolvedDisplayTripIDs(status: PhoneStatus, shelfCards: [ChapterCard]) -> Set<String> {
        status.hasExplicitSharedTripIDs ? status.sharedTripIDs : Set(shelfCards.filter(\.isShared).map(\.id))
    }
    private var effectiveSharedTripIDs: Set<String> {
        status.facts.sharing == .none ? [] : Self.resolvedDisplayTripIDs(status: status, shelfCards: shelf.cards)
    }
    private var sharedChapters: [ChapterCard] { shelf.cards.filter { effectiveSharedTripIDs.contains($0.id) } }
    private var partnerDisplayName: String {
        let trimmed = storedPartnerName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "Your partner") : trimmed
    }
    private var manageState: PhoneSharingManageModel.State {
        PhoneSharingManageModel.evaluate(.init(
            account: status.facts.account, phase: status.facts.sharing, role: status.sharingRole,
            ownChapterIDs: ownChapters.map(\.id), sharedTripIDs: effectiveSharedTripIDs, selectedTripIDs: selectedTripIDs,
            unsentCount: status.facts.unsent, isOffline: !status.facts.isOnline,
            isBusy: isExitBusy || countingUnsent || isInviting, isChapterListExpanded: isChapterListExpanded
        ))
    }
    private var syncPresentation: PhoneSettingsRule.Presentation {
        PhoneSettingsRule.presentation(.init(
            facts: status.facts, sharedChapterCount: sharedChapters.count,
            partnerName: storedPartnerName.isEmpty ? nil : storedPartnerName,
            lastSync: lastSync ?? status.combinedLastSync, storageFull: storageFull || status.combinedStorageFull,
            syncError: syncError ?? status.combinedSyncError, isSyncing: isSyncing || status.combinedIsSyncing,
            ownZoneActive: status.ownZoneActive, totalChapterCount: shelf.cards.count
        ))
    }

    var body: some View {
        let state = manageState
        List {
            exitProblemSection
            switch state.mode {
            case .invited: invitedSections(state)
            case .owner: ownerSections(state)
            case .partner: partnerSections(state)
            case .notShared: notSharedSections(state)
            case .unavailable: unavailableSection
            }
        }
        .listStyle(.insetGrouped).scrollContentBackground(.hidden)
        .background(Paper.raised.ignoresSafeArea())
        .navigationTitle("Sharing").navigationBarTitleDisplayMode(.large)
        .accessibilityIdentifier(Self.pageAccessibilityIdentifier)
        .onAppear { seedPreselection() }
        .onChange(of: shelf.cards.map(\.id)) { seedPreselection() }
        .sheet(isPresented: $isShowingChapterPicker) {
            PhoneShareChaptersPickerView(ownChapters: ownChapters, sharedIDs: effectiveSharedTripIDs) { toShare, toUnshare in
                toShare.forEach { status.setTrip($0, shared: true) }; toUnshare.forEach { status.setTrip($0, shared: false) }
            }
        }
        .sheet(item: Binding(get: { status.pendingInvitation }, set: { status.pendingInvitation = $0 })) { payload in
            if let link = payload.link { PhoneCloudShareSheet(link: link) { _ in status.pendingInvitation = nil } }
        }
        .overlay(alignment: .bottom) {
            if status.simulatedInvitationCount > 0 {
                Color.clear.frame(width: 1, height: 1).allowsHitTesting(false).accessibilityElement()
                    .accessibilityLabel(Text(verbatim: "sharing.invite.hook"))
                    .accessibilityValue(Text(verbatim: "\(status.simulatedInvitationCount):\(status.simulatedInvitationTripIDs.sorted().joined(separator: ","))"))
                    .accessibilityIdentifier("sharing.invite.hook")
            }
        }
        .chapterUnshareConfirmationDialog(chapter: $chapterToUnshare, isDisabled: { isExitBusy || status.isUnsharingTrip($0.id) }) {
            status.setTrip($0.id, shared: false)
        }
        .confirmationDialog(String(localized: "Stop sharing with your partner?"), isPresented: $confirmStop, titleVisibility: .visible) {
            Button(state.mode == .invited ? String(localized: "Withdraw invitation") : String(localized: "Stop sharing"), role: .destructive) {
                triggerExitAction { await status.stopSharing() }
            }
            .disabled(isExitBusy)
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text("Your partner is removed and every shared chapter disappears from their devices. What they wrote stays in your library, and your photos and memories are not deleted. To record together again, send a new invitation.")
        }
        .confirmationDialog(leaveTitle, isPresented: $confirmLeave, titleVisibility: .visible) {
            if unsentBeforeLeaving > 0 {
                Button(String(localized: "Sync first, then leave")) { triggerExitAction { await status.leave(sendingFirst: true) } }
                    .disabled(isExitBusy)
                Button(String(localized: "Leave anyway (these \(unsentBeforeLeaving) won't be sent)"), role: .destructive) {
                    triggerExitAction { await status.leave(sendingFirst: false) }
                }
                .disabled(isExitBusy)
            } else {
                Button(String(localized: "Leave"), role: .destructive) { triggerExitAction { await status.leave(sendingFirst: false) } }
                    .disabled(isExitBusy)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            if unsentBeforeLeaving > 0 {
                Text("Sync first, then leave, so your partner gets the last things you wrote. Without a connection, you need to get online before you can leave.")
            } else {
                Text("The shared chapters disappear from this iPhone. What you wrote has already been synced and stays with your partner. To join again, ask for a new invitation.", tableName: "Settings")
            }
        }
    }

    @ViewBuilder
    private var exitProblemSection: some View {
        if let title = activeProblemTitle {
            let reason = status.exitProblem
            let showsDiagnostics = (reason == nil || reason == .refused) && onOpenDiagnostics != nil
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label {
                        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Paper.ink).fixedSize(horizontal: false, vertical: true)
                    } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Paper.accent).accessibilityHidden(true) }
                    if reason == .offline {
                        Text(offlineExitDetail(unsent: status.facts.unsent)).font(.footnote).foregroundStyle(Paper.muted).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                    } else if showsDiagnostics, let onOpenDiagnostics {
                        Button(String(localized: "Send Diagnostics…"), action: onOpenDiagnostics)
                            .font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent).buttonStyle(.borderless).frame(minHeight: PhoneMetrics.control)
                    }
                }
                .padding(.vertical, 4).accessibilityElement(children: showsDiagnostics ? .contain : .combine)
                .accessibilityIdentifier("sharing.exit-problem")
                .listRowBackground(reason == .offline ? Paper.accent.opacity(0.09) : Paper.well).listRowSeparatorTint(Paper.line)
            }
        }
    }

    @ViewBuilder
    private func invitedSections(_ state: PhoneSharingManageModel.State) -> some View {
        Section {
            row(statusHeaderRow(avatarSymbol: "questionmark", title: String(localized: "Invitation sent"), subtitle: String(localized: "Your partner joins by opening the link in Moments on their Mac or iPhone."), pill: (String(localized: "Waiting"), false)))
            row(Button { startInvitation(tripIDs: effectiveSharedTripIDs) } label: {
                Label { Text("Send the invitation again…").font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "paperplane").accessibilityHidden(true) }
                    .foregroundStyle(Paper.accent).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2)
            }.disabled(!state.canResendInvitation || isInviting).accessibilityIdentifier("sharing.resend"))
            row(Button(role: .destructive) { confirmStop = true } label: {
                Label { Text("Withdraw invitation").font(.body).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "xmark.circle").accessibilityHidden(true) }
                    .foregroundStyle(Paper.accent).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2)
            }.disabled(isExitBusy || isInviting).accessibilityIdentifier("sharing.withdraw"))
        } header: { sectionHeader(String(localized: "Recording together with")) }
        partnerAccountSection
        chaptersSection(state: state, showsUnshare: true, title: String(localized: "Shared chapters"), emptyText: String(localized: "No chapters shared right now.", table: "Settings"),
                        footer: String(localized: "Before your partner accepts, you can still add or remove chapters without changing the invitation link.", table: "Settings"))
        Section { row(syncRow) }
    }

    @ViewBuilder
    private func ownerSections(_ state: PhoneSharingManageModel.State) -> some View {
        Section {
            row(statusHeaderRow(avatarSymbol: nil, title: partnerDisplayName, subtitle: ownerJoinedSubtitle, pill: (String(localized: "Joined"), true)))
            row(syncRow)
        } header: { sectionHeader(String(localized: "Recording together with")) }
        chaptersSection(state: state, showsUnshare: true, title: String(localized: "Shared chapters"), emptyText: String(localized: "No chapters shared right now.", table: "Settings"),
                        footer: String(localized: "Photos added to shared chapters sync to your partner automatically. New or unshared chapters stay private to your own devices, and your Mac remembers changes made here.", table: "Settings"))
        Section {
            row(Button(role: .destructive) { confirmStop = true } label: {
                Text("Stop sharing").font(.body.weight(.medium)).foregroundStyle(Paper.accent)
                    .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).padding(.vertical, 2)
            }.disabled(isExitBusy).accessibilityIdentifier("sharing.stop"))
        } footer: { sectionFooter(String(localized: "Stopping doesn’t delete any photos or memories from this iPhone or your iCloud library.", table: "Settings")) }
    }

    @ViewBuilder
    private func partnerSections(_ state: PhoneSharingManageModel.State) -> some View {
        let received = sharedChapters
        Section {
            row(VStack(alignment: .leading, spacing: 8) {
                statusHeaderRow(avatarSymbol: nil, title: String(localized: "\(partnerDisplayName) shares \(received.count) chapters with you"), subtitle: nil, pill: (String(localized: "Joined"), true))
                Text("You can look at the photos, write your own memories, keep favorites, rename places, add your own photos to shared chapters, and give a chapter a name only you see. Your partner’s memories are read-only, and your partner manages the real chapter title and cover.", tableName: "Settings")
                    .font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sharing.partner-permissions")
            }.padding(.vertical, 2))
            row(syncRow)
        } header: { sectionHeader(String(localized: "Recording together with")) }
        chaptersSection(state: state, showsUnshare: false, title: String(localized: "Chapters you received"), emptyText: String(localized: "No shared chapters yet"),
                        footer: String(localized: "The originals stay on your partner’s device; here you see smaller previews.", table: "Settings"))
        Section {
            row(Button(role: .destructive) { askToLeave() } label: {
                Text("Leave sharing", tableName: "Settings").font(.body.weight(.medium)).foregroundStyle(Paper.accent)
                    .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).padding(.vertical, 2)
            }.disabled(isExitBusy || countingUnsent).accessibilityIdentifier("sharing.leave"))
        }
    }

    @ViewBuilder
    private func notSharedSections(_ state: PhoneSharingManageModel.State) -> some View {
        let own = ownChapters
        let chosenCount = state.selectedOwnTripIDs.count
        Section {
            row(Text("Choose the chapters to share, then invite your partner. Once they join, they can see these chapters' photos and memories and keep writing. Chapters you don't choose stay private to your own devices. Originals are never uploaded, only a smaller preview.")
                .font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 4).accessibilityIdentifier("sharing.not-shared"))
        } header: { sectionHeader(String(localized: "Record together")) }
        Section {
            if own.isEmpty {
                row(Text("No chapters to share yet.", tableName: "Settings").font(.subheadline).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true))
            } else {
                ForEach(Self.notSharedVisibleChapters(own, selected: selectedTripIDs, state: state)) { card in
                    row(PhoneShareSelectableChapterRow(
                        card: card, subtitle: chapterSubtitle(card, isReceived: false),
                        isSelected: selectedTripIDs.contains(card.id), pill: nil,
                        identifier: "sharing.not-shared.chapter.\(card.id)"
                    ) { if selectedTripIDs.contains(card.id) { selectedTripIDs.remove(card.id) } else { selectedTripIDs.insert(card.id) } })
                }
                if state.showsExpandToggle(total: own.count) || (isChapterListExpanded && own.count > state.collapseThreshold) {
                    row(Button { isChapterListExpanded.toggle() } label: {
                        Text(isChapterListExpanded ? String(localized: "Show fewer", table: "Settings") : String(localized: "Show all \(own.count) chapters", table: "Settings"))
                            .font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent).fixedSize(horizontal: false, vertical: true)
                    }.accessibilityIdentifier("sharing.not-shared.toggle-expand"))
                }
            }
        } header: {
            if own.isEmpty {
                sectionHeader("\(String(localized: "Chapters to share")) · \(String(localized: "\(chosenCount) chosen"))")
            } else {
                PhoneShareSelectionHeader(
                    title: "\(String(localized: "Chapters to share")) · \(String(localized: "\(chosenCount) chosen"))",
                    titleID: nil, canSelectAll: chosenCount < own.count, canClear: chosenCount > 0,
                    selectAllID: "sharing.not-shared.selectAll", clearID: "sharing.not-shared.clear",
                    onSelectAll: { selectedTripIDs = Set(own.map(\.id)) }, onClear: { selectedTripIDs = [] }
                )
            }
        } footer: {
            sectionFooter(String(localized: "You can add more anytime from Chapters. Chapters you don’t choose stay private to your own devices and sync quietly with your iCloud.", table: "Settings"))
        }
        partnerAccountSection
        Section {
            PhoneActionButton(inviteButtonTitle(chosenCount: chosenCount), kind: .prominent, size: .large) {
                startInvitation(tripIDs: state.selectedOwnTripIDs)
            }
            .disabled(!state.canInvite || !status.canStartSharing).accessibilityIdentifier("sharing.invite")
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)).listRowBackground(Color.clear)
        }
        if status.ownZoneActive { Section { row(syncRow) } }
    }

    /// Where the invitation goes: the share lets in only the account typed
    /// here, so it works from a chat app too. The text goes to Apple alone.
    private var partnerAccountSection: some View {
        Section {
            row(TextField(String(localized: "Your partner's Apple Account", table: "Settings"), text: $partnerAccount,
                          prompt: Text("Email or phone number", tableName: "Settings"))
                .textFieldStyle(.plain).font(.body).foregroundStyle(Paper.ink)
                .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.done).focused($isTypingPartnerAccount)
                .disabled(isInviting).accessibilityIdentifier("sharing.partner-account"))
        } header: { sectionHeader(String(localized: "Your partner's Apple Account", table: "Settings")) } footer: {
            if let problem = status.invitationProblem {
                Text(problem.message).font(.footnote).foregroundStyle(Paper.accent).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sharing.partner-account.problem")
            } else {
                sectionFooter(String(localized: "Only this account can join with the invitation. Phone numbers need the country code, like +1.", table: "Settings"))
            }
        }
        .onChange(of: partnerAccount) { if !partnerAccount.isEmpty { status.clearInvitationProblem() } }
    }

    private var unavailableSection: some View {
        Section {
            row(Text(status.facts.account == .signedOut ? String(localized: "Sign in to iCloud first") : String(localized: "Sharing isn't available in this copy"))
                .font(.subheadline).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true))
        } header: { sectionHeader(String(localized: "Recording together with")) }
    }

    private func chaptersSection(state: PhoneSharingManageModel.State, showsUnshare: Bool, title: String, emptyText: String, footer: String) -> some View {
        let chapters = sharedChapters
        let visible = Array(chapters.prefix(state.visibleChapterCount(total: chapters.count)))
        let prefix = showsUnshare ? "sharing.chapter." : "sharing.received-chapter."
        return Section {
            if visible.isEmpty {
                row(Text(emptyText).font(.subheadline).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true))
            } else {
                ForEach(visible) { card in
                    row(chapterRow(card: card, showsUnshare: showsUnshare)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("\(prefix)\(card.id)"))
                }
                if state.showsExpandToggle(total: chapters.count) || (isChapterListExpanded && chapters.count > state.collapseThreshold) {
                    row(Button { isChapterListExpanded.toggle() } label: {
                        Text(isChapterListExpanded ? String(localized: "Show fewer", table: "Settings") : String(localized: "Show all \(chapters.count) chapters", table: "Settings"))
                            .font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent).fixedSize(horizontal: false, vertical: true)
                    }.accessibilityIdentifier("sharing.chapters.toggle-expand"))
                }
            }
        } header: {
            chaptersSectionHeader(title: "\(title) · \(chapters.count)", showsAdd: showsUnshare && !ownChapters.isEmpty)
        } footer: { sectionFooter(footer) }
    }

    private func chaptersSectionHeader(title: String, showsAdd: Bool) -> some View {
        let label = sectionHeader(title)
        let addBtn = Button(String(localized: "Add chapters…")) { isShowingChapterPicker = true }
            .font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent).fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4).disabled(isExitBusy || isInviting).accessibilityIdentifier("sharing.chapters.add")
        return Group {
            if !showsAdd { label }
            else if dynamicTypeSize.isAccessibilitySize { VStack(alignment: .leading, spacing: 4) { label; addBtn } }
            else { ViewThatFits(in: .horizontal) { HStack(spacing: 8) { label; Spacer(minLength: 8); addBtn }; VStack(alignment: .leading, spacing: 4) { label; addBtn } } }
        }.textCase(nil)
    }

    private func inviteButtonTitle(chosenCount: Int) -> String {
        chosenCount > 0 ? String(localized: "Invite your partner… (\(chosenCount) chapters)", table: "Settings") : String(localized: "Invite your partner…")
    }

    private func startInvitation(tripIDs: Set<String>) {
        guard !isInviting, !isExitBusy else { return }
        isTypingPartnerAccount = false
        Task {
            if await status.startShareInvitation(tripIDs: tripIDs, address: partnerAccount) { partnerAccount = "" }
        }
    }

    private func seedPreselection() {
        guard !didSeedPreselection, let preselectedTripID, ownChapters.contains(where: { $0.id == preselectedTripID }) else { return }
        didSeedPreselection = true
        selectedTripIDs.insert(preselectedTripID)
    }

    /// The not-shared checklist collapses like the shared list so Invite stays
    /// in reach; a chosen chapter past the fold stays visible.
    static func notSharedVisibleChapters<C: Identifiable>(_ own: [C], selected: Set<String>, state: PhoneSharingManageModel.State) -> [C] where C.ID == String {
        let limit = state.visibleChapterCount(total: own.count)
        return own.enumerated().filter { $0.offset < limit || selected.contains($0.element.id) }.map(\.element)
    }

    private func statusHeaderRow(avatarSymbol: String?, title: String, subtitle: String?, pill: (text: String, positive: Bool)) -> some View {
        let avatar = PhoneAvatar(face: avatarSymbol == nil ? partnerFace : nil, size: .row).overlay {
            if let symbol = avatarSymbol { Image(systemName: symbol).font(.subheadline.weight(.semibold)).foregroundStyle(Paper.partner).accessibilityHidden(true) }
            else if partnerFace == nil { Image(systemName: "person.fill").font(.subheadline).foregroundStyle(Paper.partner.opacity(0.75)).accessibilityHidden(true) }
        }
        let badge = Text(pill.text).font(.caption.weight(.medium)).foregroundStyle(pill.positive ? Paper.positive : Paper.accent)
            .padding(.horizontal, 10).padding(.vertical, 4).background((pill.positive ? Paper.positive : Paper.accent).opacity(0.14), in: Capsule())
            .fixedSize().accessibilityIdentifier("sharing.status-pill")
        let titleView = Text(title).font(.body.weight(.medium)).foregroundStyle(Paper.ink).fixedSize(horizontal: false, vertical: true)
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) { avatar; titleView }; badge
                    if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(Paper.muted).monospacedDigit().fixedSize(horizontal: false, vertical: true) }
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    avatar
                    VStack(alignment: .leading, spacing: 2) {
                        titleView
                        if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(Paper.muted).monospacedDigit().fixedSize(horizontal: false, vertical: true) }
                    }
                    Spacer(minLength: 8); badge
                }
            }
        }.padding(.vertical, 2)
    }

    private func chapterRow(card: ChapterCard, showsUnshare: Bool) -> some View {
        let thumb = PhoneShareChapterThumb(card: card)
        let meta = VStack(alignment: .leading, spacing: 2) {
            Text(card.name).font(.body.weight(.medium)).foregroundStyle(Paper.ink).fixedSize(horizontal: false, vertical: true)
            Text(chapterSubtitle(card, isReceived: !showsUnshare)).font(.footnote).foregroundStyle(Paper.muted).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }
        let isUnsharing = status.isUnsharingTrip(card.id)
        let unshare = Button {
            guard !isExitBusy, !isUnsharing else { return }
            chapterToUnshare = card
        } label: {
            Text("Stop sharing…").font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: PhoneMetrics.control, alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                .contentShape(Rectangle())
        }.buttonStyle(.borderless).disabled(isExitBusy || isUnsharing).accessibilityIdentifier("sharing.chapter.unshare.\(card.id)")
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) { HStack(spacing: 10) { thumb; meta }; if showsUnshare { unshare } }
            } else {
                HStack(spacing: 10) { thumb; meta; Spacer(minLength: 8); if showsUnshare { unshare } }
            }
        }.padding(.vertical, 2)
    }

    private var syncRow: some View {
        let model = syncPresentation
        let label = HStack(spacing: 8) {
            Image(systemName: model.syncIsProblem ? "exclamationmark.triangle.fill" : "arrow.2.circlepath")
                .foregroundStyle(model.syncIsProblem ? Paper.accent : Paper.muted).inlineIcon().accessibilityHidden(true)
            Text("Sync").font(.body).foregroundStyle(Paper.ink)
        }
        let summary = Text(SettingsPage.syncSummaryText(model.syncStatus)).font(.subheadline)
            .foregroundStyle(model.syncIsProblem ? Paper.accent : Paper.muted).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        let syncButton = Button { onSyncNow?() } label: {
            Text("Sync now").font(.subheadline.weight(.medium)).foregroundStyle(Paper.accent)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? PhoneMetrics.control : nil, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(.borderless)
        let showsSyncButton = model.canSyncNow && onSyncNow != nil
        let trailing = HStack(spacing: 8) {
            if model.isSyncingNow { PaperStatus(.waiting, String(localized: "Syncing…")).font(.subheadline) } else {
                summary
                if showsSyncButton { syncButton }
            }
        }
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    label
                    if model.isSyncingNow { PaperStatus(.waiting, String(localized: "Syncing…")).font(.subheadline) } else {
                        summary
                        if showsSyncButton { syncButton }
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) { HStack(spacing: 8) { label; Spacer(minLength: 8); trailing }; VStack(alignment: .leading, spacing: 4) { label; trailing } }
            }
        }.padding(.vertical, 2).accessibilityIdentifier("sharing.sync")
    }

    private func triggerExitAction(_ action: @escaping @MainActor () async -> Void) {
        guard !isExitBusy else { return }
        isTriggeringExit = true
        confirmStop = false
        confirmLeave = false
        Task { @MainActor in
            defer { isTriggeringExit = false }
            await action()
        }
    }

    private func askToLeave() {
        guard !countingUnsent, !isExitBusy else { return }
        countingUnsent = true
        Task { unsentBeforeLeaving = await status.unsentChanges(); countingUnsent = false; confirmLeave = true }
    }
    private var leaveTitle: String {
        unsentBeforeLeaving > 0 ? String(localized: "\(unsentBeforeLeaving) changes haven't been sent yet") : String(localized: "Leave the share?")
    }
    private var ownerJoinedSubtitle: String {
        if let joined = status.partnerJoinedAt { return String(localized: "Joined \(joined.formatted(.dateTime.year().month()))", table: "Settings") }
        return String(localized: "Shares \(sharedChapters.count) chapters")
    }
    private func chapterSubtitle(_ card: ChapterCard, isReceived: Bool) -> String {
        let countText = String(localized: "\(card.photoCount) photos")
        if isReceived { return "\(countText) · \(String(localized: "previews"))" }
        guard let start = card.startDate else { return countText }
        return "\(ChapterDateRange.text(from: start, to: card.endDate ?? start, locale: locale, calendar: calendar)) · \(countText)"
    }
    private var activeProblemTitle: String? {
        if let message = status.lastSharingError, !message.isEmpty { return message }
        guard let reason = status.exitProblem else { return nil }
        switch reason {
        case .offline: return manageState.mode == .partner ? String(localized: "You need to be online to leave the share") : String(localized: "You need to be online to stop sharing")
        case .unsent(let count): return String(localized: "\(count) changes haven't been sent yet")
        case .refused: return String(localized: "Something went wrong while syncing, and some changes may not have synced. Send diagnostics so the cause can be found.")
        }
    }
    private func offlineExitDetail(unsent: Int) -> String {
        unsent > 0
            ? String(localized: "You’re offline, so iCloud can’t be notified yet. Your \(unsent) unsent changes stay safely on this iPhone—try again once you’re online.", table: "Settings")
            : String(localized: "You’re offline, so iCloud can’t be notified yet. Try again once you’re online.", table: "Settings")
    }
    private func row<Content: View>(_ content: Content) -> some View { content.listRowBackground(Paper.well).listRowSeparatorTint(Paper.line) }
    private func sectionHeader(_ text: String) -> some View { Text(text).font(.footnote.weight(.medium)).foregroundStyle(Paper.muted).monospacedDigit().textCase(nil).accessibilityAddTraits(.isHeader) }
    private func sectionFooter(_ text: String) -> some View { Text(text).font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true).textCase(nil) }
}
