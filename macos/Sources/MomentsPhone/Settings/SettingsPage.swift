import MomentsCore
import SwiftUI
import UIKit

/// Settings, opened from the avatar at the top right of every tab (mock-up A7,
/// packages U7 and S5). Three sections: recording together & sync status, AI
/// organizing (toggle + model configuration sheet synced via iCloud Keychain),
/// and about & diagnostics. Reads only from the shared environment
/// (`PhoneStatus`, `ChapterShelf`) and shared `AISettings`; presentation rules
/// live in `PhoneSettingsRule`.
struct SettingsPage: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(PhoneStatus.self) private var status
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var aiEnabled = true
    @AppStorage(AISettings.engineKey, store: AISettings.store) private var aiEngineRaw = AISettings.defaultEngine.rawValue
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var showsAIModel = false
    @State private var shownDiagnostics: ShownDiagnosticsReport?
    @State private var requestedSync = false
    @State private var syncFeedbackTask: Task<Void, Never>?
    @State private var measuredFootprintBytes: Int64? = nil
    @State private var mediaCacheBudget: MediaCacheBudget = MediaCacheBudget.current()
    @State private var footprintRevision = 0

    private var partnerAutoSave: PartnerPhotosAutoSaveController {
        PartnerPhotosAutoSaveController.shared
    }

    /// Optional partner face image; nil until the app wiring supplies it.
    var partnerFace: Image? = nil
    /// Optional sync details not yet exposed on `PhoneStatus` (supplied once
    /// the app wiring exposes them).
    var lastSync: Date? = nil
    var storageFull: Bool = false
    var syncError: String? = nil
    var isSyncing: Bool = false
    /// Optional override for triggering manual sync (used by tests); defaults
    /// to `status.syncNow()`.
    var onSyncNow: (() -> Void)? = nil
    /// Optional override for active app language display name (used by tests/previews).
    var activeLanguageName: String? = nil
    /// Optional override for opening iOS App Settings (used by tests); defaults
    /// to opening `UIApplication.openSettingsURLString`.
    var onOpenAppSettings: (() -> Void)? = nil
    /// Optional override for local iCloud sync cache bytes (used by tests/previews).
    var syncFootprintBytes: Int64? = nil

    static let languageAccessibilityIdentifier = "settings.language"
    static let cloudFootprintAccessibilityIdentifier = "settings.cloud-footprint"
    static let partnerAutoSaveAccessibilityIdentifier = PartnerPhotosAutoSaveController.toggleAccessibilityIdentifier
    static let cacheBudgetPickerAccessibilityIdentifier = PartnerPhotosAutoSaveController.cacheBudgetPickerAccessibilityIdentifier
    static let languageRowMinHeight: CGFloat = PhoneMetrics.control
    static var appSettingsURL: URL? { URL(string: UIApplication.openSettingsURLString) }

    private var sharedChapterCount: Int {
        shelf.cards.filter(\.isShared).count
    }

    private var effectivePartnerFace: Image? {
        partnerFace ?? people?.partnerAvatarImage()
    }

    private var effectiveLastSync: Date? {
        lastSync ?? status.combinedLastSync
    }

    private var effectiveStorageFull: Bool {
        storageFull || status.combinedStorageFull
    }

    private var effectiveSyncError: String? {
        syncError ?? status.combinedSyncError
    }

    private var effectiveIsSyncing: Bool {
        isSyncing || status.combinedIsSyncing
    }

    private var isShowingSyncing: Bool {
        effectiveIsSyncing || requestedSync
    }

    private var presentation: PhoneSettingsRule.Presentation {
        PhoneSettingsRule.presentation(
            PhoneSettingsRule.Inputs(
                facts: status.facts,
                sharedChapterCount: sharedChapterCount,
                partnerName: partnerName.isEmpty ? nil : partnerName,
                lastSync: effectiveLastSync,
                storageFull: effectiveStorageFull,
                syncError: effectiveSyncError,
                isSyncing: effectiveIsSyncing,
                ownZoneActive: status.ownZoneActive,
                totalChapterCount: shelf.cards.count,
                appVersion: PhoneAppVersion.marketing,
                buildNumber: PhoneAppVersion.build
            )
        )
    }

    var body: some View {
        let model: PhoneSettingsRule.Presentation = presentation
        PhoneSheet("Settings") {
            VStack(alignment: .leading, spacing: 24) {
                sharingSection(model)
                aiSection
                languageSection
                aboutSection(model)
            }
        } leading: {
            PhoneGlassButton("Close", symbol: "xmark", iconOnly: true) {
                dismiss()
            }
            .accessibilityIdentifier("settings.close")
        } trailing: {
            EmptyView()
        }
        .phoneSheetFillsScreen()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings")
        .onAppear {
            AISettings.tieKeptKey()
            AISettings.syncWithKeychain()
            mediaCacheBudget = MediaCacheBudget.current()
            partnerAutoSave.refreshFromStore()
        }
        .task(id: "\(effectiveLastSync?.timeIntervalSinceReferenceDate ?? 0)-\(footprintRevision)") {
            guard syncFootprintBytes == nil else { return }
            let bytes: Int64 = await Self.measureLocalFootprintBytes()
            guard !Task.isCancelled else { return }
            measuredFootprintBytes = bytes
        }
        .onChange(of: effectiveIsSyncing) { (_: Bool, syncing: Bool) in
            if !syncing {
                requestedSync = false
                syncFeedbackTask?.cancel()
                syncFeedbackTask = nil
            }
        }
        .onDisappear {
            syncFeedbackTask?.cancel()
            syncFeedbackTask = nil
        }
        .sheet(isPresented: $showsAIModel) {
            PhoneAIModelSheet()
        }
        .sheet(item: $shownDiagnostics) { (shown: ShownDiagnosticsReport) in
            PhoneSendDiagnosticsSheet(report: shown.report)
        }
    }

    // MARK: - Sections

    private func sharingSection(_ model: PhoneSettingsRule.Presentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Recording together with")

            VStack(alignment: .leading, spacing: 0) {
                partnerRow(model)
                if model.showsSyncRow {
                    rowDivider
                    syncRow(model)
                }
                rowDivider
                partnerPhotosAutoSaveRow
                rowDivider
                cacheBudgetRow
            }
            .phoneGroup()

            sectionFooter("Your library syncs across your own devices with iCloud. Shared chapters are kept in your own iCloud, and only the two of you can see them. Invite your partner and choose chapters to share on your Mac.")

            if let bytes = effectiveFootprintBytes {
                Text(Self.cloudFootprintCaption(bytes: bytes))
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier(Self.cloudFootprintAccessibilityIdentifier)
            }
        }
    }

    private func partnerRow(_ model: PhoneSettingsRule.Presentation) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        partnerAvatar
                        partnerIdentityText(model)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    partnerBadgeView(model.partnerBadge)
                }
            } else {
                HStack(spacing: 12) {
                    partnerAvatar
                    partnerIdentityText(model)
                    Spacer(minLength: 8)
                    partnerBadgeView(model.partnerBadge)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.partner")
    }

    private func partnerIdentityText(_ model: PhoneSettingsRule.Presentation) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(partnerHeadingText(model.partnerHeading))
                .font(.body.weight(.medium))
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)

            if let subtitle = partnerSubtitleText(model.partnerSubtitle) {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var partnerAvatar: some View {
        let face = effectivePartnerFace
        return PhoneAvatar(face: face, size: .row)
            .overlay {
                if face == nil {
                    Image(systemName: "person.fill")
                        .font(.subheadline)
                        .foregroundStyle(Paper.partner.opacity(0.75))
                        .accessibilityHidden(true)
                }
            }
    }

    @ViewBuilder
    private func partnerBadgeView(_ badge: PhoneSettingsRule.PartnerBadge) -> some View {
        switch badge {
        case .joined:
            Text("Joined")
                .font(.caption.weight(.medium))
                .foregroundStyle(Paper.positive)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Paper.positive.opacity(0.14), in: Capsule())
                .fixedSize()
        case .waiting:
            Text("Waiting")
                .font(.caption.weight(.medium))
                .foregroundStyle(Paper.accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Paper.accent.opacity(0.14), in: Capsule())
                .fixedSize()
        case .none:
            EmptyView()
        }
    }

    private func syncRow(_ model: PhoneSettingsRule.Presentation) -> some View {
        let canTriggerSync: Bool = model.canSyncNow && !requestedSync
        return Group {
            switch model.syncStatus {
            case .storageFull:
                syncProblemBlock(
                    String(localized: "iCloud storage is full. Changes are kept on this iPhone and upload by themselves once there is space."),
                    canSyncNow: canTriggerSync,
                    showsDiagnostics: false
                )
            case .updateNeeded:
                syncProblemBlock(
                    String(localized: "Update Moments to keep syncing"),
                    canSyncNow: false,
                    showsDiagnostics: false
                )
            case .error(let message):
                syncProblemBlock(
                    message,
                    canSyncNow: canTriggerSync,
                    showsDiagnostics: true
                )
            case .offline, .syncing, .waitingToSend, .upToDate, .waitingForFirstSync:
                if canTriggerSync {
                    Button {
                        triggerSyncNow()
                    } label: {
                        syncInlineRow(model, showsSyncAction: true)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(String(localized: "Sync now"))
                } else {
                    syncInlineRow(model, showsSyncAction: false)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.sync")
    }

    private func syncInlineRow(_ model: PhoneSettingsRule.Presentation, showsSyncAction: Bool) -> some View {
        let statusText: String = syncSummaryText(model.syncStatus)
        let statusColor: Color = model.syncIsProblem ? Paper.accent : Paper.muted

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                syncLabel(isProblem: model.syncIsProblem)
                Spacer(minLength: 8)
                syncInlineTrailing(
                    model: model,
                    statusText: statusText,
                    statusColor: statusColor,
                    showsSyncAction: showsSyncAction,
                    singleLine: true
                )
            }
            VStack(alignment: .leading, spacing: 4) {
                syncLabel(isProblem: model.syncIsProblem)
                syncInlineTrailing(
                    model: model,
                    statusText: statusText,
                    statusColor: statusColor,
                    showsSyncAction: showsSyncAction,
                    singleLine: false
                )
            }
        }
    }

    @ViewBuilder
    private func syncInlineTrailing(
        model: PhoneSettingsRule.Presentation,
        statusText: String,
        statusColor: Color,
        showsSyncAction: Bool,
        singleLine: Bool
    ) -> some View {
        if isShowingSyncing {
            PaperStatus(.waiting, syncingLabel(for: model.syncStatus, statusText: statusText))
                .font(.subheadline)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: !singleLine)
        } else {
            HStack(spacing: 8) {
                Text(statusText)
                    .font(.subheadline)
                    .foregroundStyle(statusColor)
                    .monospacedDigit()
                    .lineLimit(singleLine ? 1 : nil)
                    .fixedSize(horizontal: false, vertical: !singleLine)
                if showsSyncAction {
                    Text(String(localized: "Sync now"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.accent)
                        .fixedSize()
                }
            }
        }
    }

    private func syncingLabel(for syncStatus: PhoneSettingsRule.SyncStatus, statusText: String) -> String {
        if case .syncing = syncStatus {
            return statusText
        }
        return String(localized: "Syncing…")
    }

    private func syncProblemBlock(_ message: String, canSyncNow: Bool, showsDiagnostics: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            syncLabel(isProblem: true)
            PaperStatus(.problem, message)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            if isShowingSyncing {
                PaperStatus(.waiting, String(localized: "Syncing…"))
                    .font(.footnote)
            } else if canSyncNow || showsDiagnostics {
                HStack(spacing: 16) {
                    if canSyncNow {
                        Button(String(localized: "Sync now")) {
                            triggerSyncNow()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.accent)
                        .buttonStyle(.plain)
                        .frame(minHeight: PhoneMetrics.control)
                        .accessibilityIdentifier("settings.sync-now")
                    }
                    if showsDiagnostics {
                        Button(String(localized: "Send Diagnostics…")) {
                            openDiagnostics()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.accent)
                        .buttonStyle(.plain)
                        .frame(minHeight: PhoneMetrics.control)
                        .accessibilityIdentifier("settings.sync-diagnostics")
                    }
                }
            }
        }
    }

    private func triggerSyncNow() {
        requestedSync = true
        if let onSyncNow {
            onSyncNow()
        } else {
            status.syncNow()
        }
        syncFeedbackTask?.cancel()
        syncFeedbackTask = Task {
            try? await Task.sleep(for: .milliseconds(1_500))
            guard !Task.isCancelled else { return }
            if !effectiveIsSyncing {
                requestedSync = false
            }
        }
    }

    private func syncLabel(isProblem: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isProblem ? "exclamationmark.triangle.fill" : "arrow.2.circlepath")
                .foregroundStyle(isProblem ? Paper.accent : Paper.muted)
                .inlineIcon()
                .accessibilityHidden(true)
            Text("Sync")
                .font(.body)
                .foregroundStyle(Paper.ink)
        }
    }

    private var partnerPhotosAutoSaveRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(
                String(localized: "Save partner’s shared photos to Apple Photos"),
                isOn: Binding(
                    get: { partnerAutoSave.isEnabled },
                    set: { partnerAutoSave.setEnabled($0) }
                )
            )
            .font(.body)
            .foregroundStyle(Paper.ink)
            .accessibilityIdentifier(Self.partnerAutoSaveAccessibilityIdentifier)

            if partnerAutoSave.isEnabled {
                switch partnerAutoSave.permissionState {
                case .limited:
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "Limited Apple Photos access is active. Already-saved AirDrop originals outside your selection can’t be matched automatically; allow Full Access in System Settings to avoid duplicates."))
                            .font(.footnote)
                            .foregroundStyle(Paper.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(PartnerPhotosAutoSaveController.permissionNoteAccessibilityIdentifier)
                        Button(String(localized: "Open System Settings")) {
                            openAppLanguageSettings()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.accent)
                        .buttonStyle(.plain)
                    }
                case .denied, .restricted:
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "Moments needs Apple Photos access to save your partner’s shared photos. They remain visible inside Moments."))
                            .font(.footnote)
                            .foregroundStyle(Paper.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(PartnerPhotosAutoSaveController.permissionNoteAccessibilityIdentifier)
                        Button(String(localized: "Open System Settings")) {
                            openAppLanguageSettings()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.accent)
                        .buttonStyle(.plain)
                    }
                case .authorized, .notDetermined:
                    if partnerAutoSave.unsavedCount > 0 {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(
                                partnerAutoSave.backfillPausedForConditions
                                    ? String(localized: "Waiting for Wi-Fi to save remaining photos.")
                                    : String(localized: "\(partnerAutoSave.unsavedCount) shared photos waiting to save to Apple Photos.")
                            )
                            .font(.footnote)
                            .foregroundStyle(Paper.muted)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button(String(localized: "Save All Now")) {
                                partnerAutoSave.saveAllNow()
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Paper.accent)
                            .buttonStyle(.plain)
                            .disabled(partnerAutoSave.isRunningBackfill)
                            .accessibilityIdentifier(PartnerPhotosAutoSaveController.saveAllAccessibilityIdentifier)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var cacheBudgetRow: some View {
        HStack(spacing: 8) {
            Text(String(localized: "iCloud media cache limit"))
                .font(.body)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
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
            .labelsHidden()
            .pickerStyle(.menu)
            .tint(Paper.accent)
            .accessibilityIdentifier(Self.cacheBudgetPickerAccessibilityIdentifier)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// AI organizing section (mock-up A7, package S5): green iOS 26 toggle,
    /// model picker row opening the synced/manual configuration sheet, and the
    /// privacy explanation footer.
    private var aiSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Organize with AI")

            VStack(alignment: .leading, spacing: 0) {
                Toggle("Organize memories with AI after you write", isOn: $aiEnabled)
                    .font(.body)
                    .foregroundStyle(Paper.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .accessibilityIdentifier("settings.ai-enabled")

                if aiEnabled {
                    rowDivider

                    Button {
                        showsAIModel = true
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Text("Model")
                                    .font(.body)
                                    .foregroundStyle(Paper.ink)
                                Spacer(minLength: 8)
                                Text(aiModelSummary)
                                    .font(.subheadline)
                                    .foregroundStyle(Paper.muted)
                                    .lineLimit(1)
                                Image(systemName: "chevron.forward")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Paper.muted)
                                    .accessibilityHidden(true)
                            }
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Model")
                                        .font(.body)
                                        .foregroundStyle(Paper.ink)
                                    Text(aiModelSummary)
                                        .font(.subheadline)
                                        .foregroundStyle(Paper.muted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.forward")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Paper.muted)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.ai-model")
                }
            }
            .phoneGroup()

            sectionFooter("Only the words you write, dates and place names are sent, never photos. Your words are never changed.")
        }
    }

    private var aiModelSummary: String {
        let engine = AIEngine(rawValue: aiEngineRaw) ?? AISettings.defaultEngine
        switch engine {
        case .onDevice:
            return String(localized: "On-device model")
        case .cloud:
            return String(localized: "Custom")
        }
    }

    private var resolvedLanguageName: String {
        if let activeLanguageName {
            return activeLanguageName
        }
        return PhoneSettingsRule.appLanguageDisplayName(
            preferredLocalizations: Bundle.main.preferredLocalizations,
            fallbackIdentifier: Locale.current.language.languageCode?.identifier
        )
    }

    private var effectiveFootprintBytes: Int64? {
        syncFootprintBytes ?? measuredFootprintBytes
    }

    private var languageSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                openAppLanguageSettings()
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text("Language")
                            .font(.body)
                            .foregroundStyle(Paper.ink)
                        Spacer(minLength: 8)
                        Text(verbatim: resolvedLanguageName)
                            .font(.subheadline)
                            .foregroundStyle(Paper.muted)
                            .lineLimit(1)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Paper.muted)
                            .accessibilityHidden(true)
                    }
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Language")
                                .font(.body)
                                .foregroundStyle(Paper.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(verbatim: resolvedLanguageName)
                                .font(.subheadline)
                                .foregroundStyle(Paper.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Paper.muted)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(minHeight: Self.languageRowMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(Self.languageAccessibilityIdentifier)
        }
        .phoneGroup()
    }

    func openAppLanguageSettings() {
        if let onOpenAppSettings {
            onOpenAppSettings()
            return
        }
        guard let url = Self.appSettingsURL else { return }
        UIApplication.shared.open(url)
    }

    static func cloudFootprintCaption(bytes: Int64) -> String {
        let size: String = CloudSyncFootprint.formattedSize(bytes: bytes)
        return String(
            localized: "Moments iCloud sync cache: \(size) · Full-resolution originals stay in Apple iCloud Photos on demand and are never duplicated."
        )
    }

    static func measureLocalFootprintBytes(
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

    private func aboutSection(_ model: PhoneSettingsRule.Presentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("About")

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("Version")
                        .font(.body)
                        .foregroundStyle(Paper.ink)
                    Spacer(minLength: 8)
                    Text(verbatim: model.versionText)
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.version")

                rowDivider

                Button {
                    openDiagnostics()
                } label: {
                    HStack(spacing: 8) {
                        Text("Send Diagnostics…")
                            .font(.body)
                            .foregroundStyle(Paper.ink)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Paper.muted)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.sendDiagnostics")
            }
            .phoneGroup()

            sectionFooter("Notifications and language follow your iPhone's Settings.")
        }
    }

    // MARK: - Helpers

    private func sectionHeader(_ titleKey: LocalizedStringKey) -> some View {
        Text(titleKey)
            .font(.footnote.weight(.medium))
            .foregroundStyle(Paper.muted)
            .padding(.horizontal, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func sectionFooter(_ textKey: LocalizedStringKey) -> some View {
        Text(textKey)
            .font(.footnote)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Paper.line)
            .frame(height: 0.5)
            .padding(.leading, 16)
    }

    private func partnerHeadingText(_ heading: PhoneSettingsRule.PartnerHeading) -> String {
        switch heading {
        case .partner(let name):
            name ?? String(localized: "Your partner")
        case .invitationSent:
            String(localized: "Invitation sent")
        case .noSharedChapters:
            String(localized: "No shared chapters yet")
        case .signInToICloud:
            String(localized: "Sign in to iCloud first")
        case .unavailableInThisBuild:
            String(localized: "Sharing isn't available in this copy")
        case .checking:
            String(localized: "Waiting")
        }
    }

    private func partnerSubtitleText(_ subtitle: PhoneSettingsRule.PartnerSubtitle) -> String? {
        switch subtitle {
        case .sharedChapters(let count):
            // Counts go through String(localized:) so the catalog's "%lld" entry matches.
            String(localized: "Shares \(count) chapters")
        case .joining:
            String(localized: "Joining the shared chapters. The photos appear here in a moment.")
        case .none:
            nil
        }
    }

    private func syncSummaryText(_ status: PhoneSettingsRule.SyncStatus) -> String {
        switch status {
        case .storageFull:
            return String(localized: "iCloud storage is full. Changes are kept on this iPhone and upload by themselves once there is space.")
        case .updateNeeded:
            return String(localized: "Update Moments to keep syncing")
        case .offline:
            return String(localized: "No connection")
        case .error(let message):
            return message
        case .syncing(let remaining):
            return String(localized: "Syncing, \(remaining) left")
        case .waitingToSend(let count):
            return String(localized: "\(count) changes waiting to be sent")
        case .upToDate(let date):
            let timestamp: Date = date ?? .now
            let relative: String = timestamp.formatted(.relative(presentation: .named))
            return String(localized: "Up to date · \(relative)")
        case .waitingForFirstSync:
            return String(localized: "Waiting for the first sync")
        }
    }

    private func openDiagnostics() {
        let report: DiagnosticsReport = PhoneDiagnosticsReportBuilder.build(
            facts: status.facts,
            cards: shelf.cards,
            isOwner: status.isShareOwner,
            lastSync: effectiveLastSync,
            isSyncing: effectiveIsSyncing,
            lastSyncError: status.combinedLastSyncError ?? syncError,
            lastSharingError: status.lastSharingErrorCode,
            ownSync: status.ownSyncDiagnostics
        )
        shownDiagnostics = ShownDiagnosticsReport(report: report)
    }
}

/// One opening of the diagnostics sheet.
private struct ShownDiagnosticsReport: Identifiable {
    let id = UUID()
    let report: DiagnosticsReport
}
