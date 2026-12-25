import MomentsCore
import SwiftUI
import UIKit

/// Presentation and selection logic for the iPhone Settings › Language
/// translation controls (auto-translate toggle and default translation engine).
enum PhoneLanguageTranslationPresentation {
    struct State: Equatable {
        let isAutoTranslateEnabled: Bool
        let showsDefaultEnginePicker: Bool
        let selectedEngine: TranslationDefaultEngine
        let isAppleSelectable: Bool
        let isCloudAISelectable: Bool
        let showsAIConfigurationHint: Bool
    }

    @MainActor
    static func state(for model: TranslationSettingsModel) -> State {
        State(
            isAutoTranslateEnabled: model.isAutoTranslateEnabled,
            showsDefaultEnginePicker: model.isAutoTranslateEnabled,
            selectedEngine: model.effectiveDefaultEngine,
            isAppleSelectable: true,
            isCloudAISelectable: model.isCloudAIConfigured,
            showsAIConfigurationHint: model.isAutoTranslateEnabled && !model.isCloudAIConfigured
        )
    }

    /// Applies an engine tap from the iPhone Settings Language section.
    /// Returns `true` when the engine is selectable and applied, `false` when
    /// blocked (for example tapping `.cloudAI` while cloud AI is unconfigured).
    @MainActor
    @discardableResult
    static func selectEngine(
        _ engine: TranslationDefaultEngine,
        in model: TranslationSettingsModel
    ) -> Bool {
        guard engine == .apple || model.isCloudAIConfigured else { return false }
        model.defaultEngine = engine
        return true
    }
}

/// Automatic media cache budget selection for iPhone Settings (product #33).
/// Replaces the manual cache-limit dropdown with automatic disk-aware sizing.
enum PhoneSettingsCachePolicy {
    /// Available-capacity threshold below which automatic caching trims to 500 MB.
    static let lowDiskThresholdBytes: Int64 = 4 * 1_024 * 1_024 * 1_024

    static func automaticBudget(availableCapacityBytes: Int64?) -> MediaCacheBudget {
        if let available = availableCapacityBytes, available < lowDiskThresholdBytes {
            return .mb500
        }
        return MediaCacheBudget.default
    }

    static func currentAvailableCapacityBytes() -> Int64? {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage {
            return important
        }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    @MainActor
    @discardableResult
    static func syncAutomaticBudget(
        defaults: UserDefaults = .standard,
        availableCapacityBytes: Int64? = currentAvailableCapacityBytes(),
        apply: (@MainActor (MediaCacheBudget) -> Void)? = nil
    ) -> MediaCacheBudget {
        let target: MediaCacheBudget = automaticBudget(availableCapacityBytes: availableCapacityBytes)
        if MediaCacheBudget.current(in: defaults) != target {
            if let apply {
                apply(target)
            } else {
                PartnerPhotosAutoSaveController.applyCacheBudget(target, defaults: defaults)
            }
        }
        return target
    }
}

/// Settings, opened from the gear at the top left of every tab (mock-up A7,
/// packages U7, S5 and 2-C1). Uses a native `List(.insetGrouped)` inside
/// `PhoneNavigationSheet` so AI Model and Send Diagnostics push in as
/// second-level pages instead of stacking modal sheets. Reads only from the
/// shared environment (`PhoneStatus`, `ChapterShelf`, `PhoneActions`,
/// `PhonePeople`) and shared `AISettings` / `TranslationSettingsModel`;
/// presentation rules live in `PhoneSettingsRule`.
struct SettingsPage: View {
    private enum Subpage: Hashable {
        case sharingManage(preselectedTripID: String? = nil)
        case sharedPerson(SharedPerson.ID)
        /// Today's page beside the list; decided when it opens, as it stays
        /// open while its link makes the partner one of the list.
        case invitePartner(preselectedTripID: String? = nil)
        case aiModel
        case personBindings
        case diagnostics(ShownDiagnosticsReport)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PhoneStatus.self) private var status
    @Environment(ChapterShelf.self) private var shelf
    @Environment(PhoneActions.self) private var actions: PhoneActions?
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(PhoneDailyStore.self) private var daily: PhoneDailyStore?
    @Environment(PhoneRouter.self) private var router: PhoneRouter?
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var aiEnabled = true
    @AppStorage(AISettings.engineKey, store: AISettings.store) private var aiEngineRaw = AISettings.defaultEngine.rawValue
    @AppStorage(AuthorNames.myNameKey) private var myName = ""
    @Environment(\.peopleSharing) private var peopleSharing
    @AppStorage(AuthorNames.partnerNameKey) private var partnerName = ""
    @State private var path: [Subpage] = []
    @State private var requestedSync = false
    @State private var syncFeedbackTask: Task<Void, Never>?
    @State private var measuredFootprintBytes: Int64? = nil
    @State private var translationSettings: TranslationSettingsModel
    @State private var weatherEnabled: Bool
    @State private var alwaysHideWidgetLockScreenText: Bool

    private let weatherDefaults: UserDefaults
    private let weatherArguments: [String]
    private let widgetWriter: WidgetSnapshotWriter

    private var partnerAutoSave: PartnerPhotosAutoSaveController {
        PartnerPhotosAutoSaveController.shared
    }

    /// Optional partner face image; nil until the app wiring supplies it.
    var partnerFace: Image?
    /// Optional sync details not yet exposed on `PhoneStatus` (supplied once
    /// the app wiring exposes them).
    var lastSync: Date?
    var storageFull: Bool
    var syncError: String?
    var isSyncing: Bool
    /// Optional override for triggering manual sync (used by tests); defaults
    /// to `status.syncNow()`.
    var onSyncNow: (() -> Void)?
    /// Optional override for active app language display name (used by tests/previews).
    var activeLanguageName: String?
    /// Optional override for opening iOS App Settings (used by tests); defaults
    /// to opening `UIApplication.openSettingsURLString`.
    var onOpenAppSettings: (() -> Void)?
    /// Optional override for opening iPhone's AI model settings (used by tests);
    /// defaults to presenting `PhoneAIModelSheet`.
    var onOpenAISettings: (() -> Void)?
    /// Optional override for local iCloud sync cache bytes (used by tests/previews).
    var syncFootprintBytes: Int64?

    @MainActor
    init(
        partnerFace: Image? = nil,
        lastSync: Date? = nil,
        storageFull: Bool = false,
        syncError: String? = nil,
        isSyncing: Bool = false,
        onSyncNow: (() -> Void)? = nil,
        activeLanguageName: String? = nil,
        onOpenAppSettings: (() -> Void)? = nil,
        onOpenAISettings: (() -> Void)? = nil,
        syncFootprintBytes: Int64? = nil,
        translationDefaults: UserDefaults = TranslationSettings.store,
        cloudAIConfiguredProvider: @escaping () -> Bool = { TranslationSettings.isCloudAIConfigured() },
        translationSettings: TranslationSettingsModel? = nil,
        weatherDefaults: UserDefaults = WeatherSettings.store,
        weatherArguments: [String] = ProcessInfo.processInfo.arguments,
        widgetWriter: WidgetSnapshotWriter = .shared
    ) {
        self.partnerFace = partnerFace
        self.lastSync = lastSync
        self.storageFull = storageFull
        self.syncError = syncError
        self.isSyncing = isSyncing
        self.onSyncNow = onSyncNow
        self.activeLanguageName = activeLanguageName
        self.onOpenAppSettings = onOpenAppSettings
        self.onOpenAISettings = onOpenAISettings
        self.syncFootprintBytes = syncFootprintBytes
        self.weatherDefaults = weatherDefaults
        self.weatherArguments = weatherArguments
        self.widgetWriter = widgetWriter
        self._weatherEnabled = State(
            initialValue: WeatherSettings.isEnabled(in: weatherDefaults, arguments: weatherArguments)
        )
        self._alwaysHideWidgetLockScreenText = State(
            initialValue: widgetWriter.alwaysHideTextOnLockScreen
        )
        self._translationSettings = State(
            initialValue: translationSettings ?? TranslationSettingsModel(
                defaults: translationDefaults,
                cloudAIConfiguredProvider: cloudAIConfiguredProvider
            )
        )
    }

    static let languageAccessibilityIdentifier = "settings.language"
    static let autoTranslateAccessibilityIdentifier = "settings.language.autoTranslate"
    static let defaultEngineAppleAccessibilityIdentifier = "settings.language.engine.apple"
    static let defaultEngineCloudAIAccessibilityIdentifier = "settings.language.engine.cloudAI"
    static let defaultEngineAIHintAccessibilityIdentifier = "settings.language.engine.aiHint"
    static let defaultEngineSetupAIAccessibilityIdentifier = "settings.language.engine.setupAI"
    static let autoTranslateStatusAccessibilityIdentifier = "settings.language.autoTranslateStatus"
    static let cloudFootprintAccessibilityIdentifier = "settings.cloud-footprint"
    static let exportMemoriesAccessibilityIdentifier = "settings.export-memories"
    static let iCloudBackupNoteAccessibilityIdentifier = "settings.icloud-backup-note"
    static let weatherEnabledAccessibilityIdentifier = "settings.weather.enabled"
    static let weatherNoteAccessibilityIdentifier = "settings.weather.note"
    static let personBindingsAccessibilityIdentifier = "settings.personBindings"
    static let widgetLockScreenHideAccessibilityIdentifier = "settings.widgets.alwaysHideLockScreen"
    static let widgetLockScreenNoteAccessibilityIdentifier = "settings.widgets.lockScreenNote"
    static let partnerAutoSaveAccessibilityIdentifier = PartnerPhotosAutoSaveController.toggleAccessibilityIdentifier
    static let languageRowMinHeight: CGFloat = PhoneMetrics.control
    static var appSettingsURL: URL? { URL(string: UIApplication.openSettingsURLString) }

    /// Fault/problem sync rows expose interactive action buttons ("Sync now",
    /// "Send Diagnostics…") so VoiceOver must traverse their children via
    /// `.contain` instead of swallowing them with `.combine` (tech #39).
    static func usesContainedSyncAccessibility(for syncStatus: PhoneSettingsRule.SyncStatus) -> Bool {
        switch syncStatus {
        case .storageFull, .updateNeeded, .error:
            return true
        case .offline, .syncing, .waitingToSend, .upToDate, .waitingForFirstSync:
            return false
        }
    }

    private var sharedChapterCount: Int {
        shelf.cards.filter(\.isShared).count
    }

    /// Everybody on the page behind the sharing row while it has a row for each
    /// person; nil while it is today's page, and while a share is being joined.
    private var listedPeople: [SharedPerson]? {
        guard status.facts.account == .signedIn, status.facts.sharing != .joining,
              let peopleSharing, PeopleSharingText.showsPeople(peopleSharing) else { return nil }
        return peopleSharing.people
    }

    /// The partner's face stands only for the partner.
    private var rowFace: Image? {
        guard let listedPeople else { return effectivePartnerFace }
        let isPartnerThere: Bool = listedPeople.contains { (person: SharedPerson) -> Bool in person.hasJoined && PartnerShare.isPartner(person) }
        return isPartnerThere ? effectivePartnerFace : nil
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
        let model: PhoneSettingsRule.Presentation = listedPeople.map { presentation.counting($0, partnerName: partnerName, asShown: shelf.shown) } ?? presentation
        PhoneNavigationSheet(path: $path) {
            List {
                sharingSection(model)
                backupSection
                aiSection
                if daily?.isBindingsAvailable == true {
                    memoriesAndDailySection
                }
                languageSection
                weatherSection
                widgetsSection
                aboutSection(model)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Paper.raised.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) {
                        dismiss()
                    }
                    .accessibilityIdentifier("settings.close")
                }
            }
            .accessibilityIdentifier("settings")
        } destination: { (subpage: Subpage) in
            switch subpage {
            case .sharingManage(let preselectedTripID):
                if let peopleSharing, PeopleSharingText.showsPeople(peopleSharing) {
                    SharePeoplePage(sharing: peopleSharing) { (id: SharedPerson.ID) in
                        path.append(.sharedPerson(id))
                    } onInvitePartner: { path.append(.invitePartner()) }
                } else {
                    partnerPage(preselectedTripID: preselectedTripID)
                }
            case .invitePartner(let preselectedTripID):
                partnerPage(preselectedTripID: preselectedTripID)
            case .sharedPerson(let id):
                if let peopleSharing { SharePersonPage(sharing: peopleSharing, personID: id) }
            case .aiModel:
                PhoneAIModelSheet(isPushed: true, onCommit: {
                    translationSettings.reload()
                })
            case .personBindings:
                if daily?.isBindingsAvailable == true {
                    PersonBindingSettingsView()
                }
            case .diagnostics(let shown):
                PhoneSendDiagnosticsSheet(report: shown.report, isPushed: true)
            }
        }
        .phoneSheetFillsScreen()
        .onAppear {
            AISettings.tieKeptKey()
            AISettings.syncWithKeychain()
            if !AppIdentityMigration.isTestProcess {
                _ = PhoneSettingsCachePolicy.syncAutomaticBudget()
            }
            partnerAutoSave.refreshFromStore()
            translationSettings.reload()
            if daily?.isBindingsAvailable == true {
                daily?.reloadPersonBindings()
            }
            weatherEnabled = WeatherSettings.isEnabled(in: weatherDefaults, arguments: weatherArguments)
            alwaysHideWidgetLockScreenText = widgetWriter.alwaysHideTextOnLockScreen
            switch router?.consumePendingSettingsSubpageRequest() {
            case .personBindings:
                if daily?.isBindingsAvailable == true, path.last != .personBindings {
                    path.append(.personBindings)
                }
            case .sharingManage(let preselectedTripID):
                if status.facts.account == .signedIn {
                    if preselectedTripID != nil, let peopleSharing, PeopleSharingText.showsPeople(peopleSharing),
                       PeopleSharingText.invitesPartnerAsToday(peopleSharing) {
                        path.append(.invitePartner(preselectedTripID: preselectedTripID))
                    } else {
                        path.append(.sharingManage(preselectedTripID: preselectedTripID))
                    }
                }
            case nil:
                break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .weatherSettingsDidChange)) { (_: Notification) in
            let current = WeatherSettings.isEnabled(in: weatherDefaults, arguments: weatherArguments)
            if weatherEnabled != current {
                weatherEnabled = current
            }
        }
        .onChange(of: path) { (oldPath: [Subpage], newPath: [Subpage]) in
            if oldPath.contains(.aiModel), !newPath.contains(.aiModel) {
                translationSettings.reload()
            }
        }
        .onChange(of: daily?.isBindingsAvailable ?? false) { (_: Bool, available: Bool) in
            if !available {
                path.removeAll { $0 == .personBindings }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .aiKeySaved)) { (_: Notification) in
            translationSettings.reload()
        }
        .onChange(of: aiEnabled) { (_: Bool, _: Bool) in
            translationSettings.reload()
        }
        .onChange(of: aiEngineRaw) { (_: String, _: String) in
            translationSettings.reload()
        }
        .task(id: effectiveLastSync?.timeIntervalSinceReferenceDate ?? 0) {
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
    }

    /// Today's page for sharing with one partner.
    private func partnerPage(preselectedTripID: String?) -> some View {
        PhoneSharingManageView(
            preselectedTripID: preselectedTripID,
            partnerFace: effectivePartnerFace,
            lastSync: effectiveLastSync,
            storageFull: effectiveStorageFull,
            syncError: effectiveSyncError,
            isSyncing: effectiveIsSyncing,
            onSyncNow: { triggerSyncNow() },
            onOpenDiagnostics: { openDiagnostics() }
        )
    }

    // MARK: - Sections

    private func sharingSection(_ model: PhoneSettingsRule.Presentation) -> some View {
        Section {
            if status.facts.account == .signedIn {
                NavigationLink(value: Subpage.sharingManage(preselectedTripID: nil)) {
                    partnerRow(model)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.partner")
                .listRowBackground(Paper.well)
                .listRowSeparatorTint(Paper.line)
            } else {
                partnerRow(model)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.partner")
                    .listRowBackground(Paper.well)
                    .listRowSeparatorTint(Paper.line)
            }
            if model.showsSyncRow {
                syncRow(model)
                    .listRowBackground(Paper.well)
                    .listRowSeparatorTint(Paper.line)
            }
            partnerPhotosAutoSaveRow
                .listRowBackground(Paper.well)
                .listRowSeparatorTint(Paper.line)
        } header: {
            sectionHeader("Recording together with")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(
                    "Sharing sends clear previews and manages cache automatically so it stays light on storage. Turn on auto-save to keep your partner’s shared photos in Apple Photos too. You can invite your partner and manage shared chapters on either Mac or iPhone.",
                    tableName: "Settings"
                )
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)

                if let bytes = effectiveFootprintBytes {
                    Text(Self.cloudFootprintCaption(bytes: bytes))
                        .font(.footnote)
                        .foregroundStyle(Paper.muted)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(Self.cloudFootprintAccessibilityIdentifier)
                }
            }
            .textCase(nil)
        }
    }

    private var backupSection: some View {
        Section {
            ShareLink(
                item: memoryArchiveDocument,
                preview: SharePreview(String(localized: "Our memories"))
            ) {
                HStack(spacing: 8) {
                    Text("Save Memories as Text…")
                        .font(.body)
                        .foregroundStyle(Paper.ink)
                    Spacer(minLength: 8)
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline)
                        .foregroundStyle(Paper.muted)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .tint(Paper.ink)
            .accessibilityIdentifier(Self.exportMemoriesAccessibilityIdentifier)
            .listRowBackground(Paper.well)
            .listRowSeparatorTint(Paper.line)
        } header: {
            sectionHeader("Backup")
        } footer: {
            Text(
                "Your memories are saved automatically in your iCloud. If you get a new iPhone or reinstall Moments, they come back on their own.",
                tableName: "Settings"
            )
            .font(.footnote)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .textCase(nil)
            .accessibilityIdentifier(Self.iCloudBackupNoteAccessibilityIdentifier)
        }
    }

    private var memoryArchiveDocument: PhoneMemoryArchiveDocument {
        let shelf = self.shelf
        let actions = self.actions
        let people = self.people
        let myName = self.myName
        let partnerName = self.partnerName
        return PhoneMemoryArchiveDocument {
            await MainActor.run {
                PhoneMemoryArchiveBuilder.renderMarkdown(
                    shelf: shelf,
                    actions: actions,
                    people: people,
                    myName: myName,
                    partnerName: partnerName
                )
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
        .padding(.vertical, 2)
    }

    private func partnerIdentityText(_ model: PhoneSettingsRule.Presentation) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(partnerHeadingText(model.partnerHeading))
                .font(.body.weight(.medium))
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)

            if let subtitle = partnerSubtitleText(model) {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var partnerAvatar: some View {
        let face = rowFace
        return PhoneAvatar(face: face, size: .row)
            .overlay {
                if face == nil {
                    Image(systemName: "person.fill")
                        .font(.subheadline)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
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
        let containsInteractiveChildren: Bool = Self.usesContainedSyncAccessibility(for: model.syncStatus)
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
                    .tint(Paper.ink)
                    .accessibilityHint(String(localized: "Sync now"))
                } else {
                    syncInlineRow(model, showsSyncAction: false)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: containsInteractiveChildren ? .contain : .combine)
        .accessibilityIdentifier("settings.sync")
    }

    private func syncInlineRow(_ model: PhoneSettingsRule.Presentation, showsSyncAction: Bool) -> some View {
        let statusText: String = Self.syncSummaryText(model.syncStatus)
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
            VStack(alignment: .leading, spacing: 6) {
                syncLabel(isProblem: true)
                PaperStatus(.problem, message)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)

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
                        .buttonStyle(.borderless)
                        .frame(minHeight: PhoneMetrics.control)
                        .accessibilityIdentifier("settings.sync-now")
                    }
                    if showsDiagnostics {
                        Button(String(localized: "Send Diagnostics…")) {
                            openDiagnostics()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.accent)
                        .buttonStyle(.borderless)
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
                        .buttonStyle(.borderless)
                        .frame(minHeight: PhoneMetrics.control, alignment: .leading)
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
                        .buttonStyle(.borderless)
                        .frame(minHeight: PhoneMetrics.control, alignment: .leading)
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
                            .buttonStyle(.borderless)
                            .frame(minHeight: PhoneMetrics.control)
                            .disabled(partnerAutoSave.isRunningBackfill)
                            .accessibilityIdentifier(PartnerPhotosAutoSaveController.saveAllAccessibilityIdentifier)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// AI organizing section (mock-up A7, package S5): green iOS 26 toggle,
    /// model picker row pushing the synced/manual configuration subpage, and
    /// the privacy explanation footer.
    private var aiSection: some View {
        Section {
            Toggle("Organize memories with AI after you write", isOn: $aiEnabled)
                .font(.body)
                .foregroundStyle(Paper.ink)
                .accessibilityIdentifier("settings.ai-enabled")
                .listRowBackground(Paper.well)
                .listRowSeparatorTint(Paper.line)

            if aiEnabled {
                NavigationLink(value: Subpage.aiModel) {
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
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Model")
                                .font(.body)
                                .foregroundStyle(Paper.ink)
                            Text(aiModelSummary)
                                .font(.subheadline)
                                .foregroundStyle(Paper.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .accessibilityIdentifier("settings.ai-model")
                .listRowBackground(Paper.well)
                .listRowSeparatorTint(Paper.line)
            }
        } header: {
            sectionHeader("Organize with AI")
        } footer: {
            sectionFooter("Organizing a memory sends only the words you write, dates and place names, never photos. Drawing a chapter's film also sends scaled-down photos, the words you and your partner wrote, the chapter name either of you chose and who is in the photos; the page says so before “Start Drawing”. Your words are never changed.", tableName: "Settings")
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

    private var personBindingSummary: String {
        _ = daily?.bindingsRevision
        let summaries = (people?.people ?? []).map {
            PersonBindingPersonSummary(id: $0.id, name: $0.name, relation: $0.relation, photoCount: $0.photoCount)
        }
        let count = PersonBindingListModel.build(
            people: summaries, circles: daily?.bindingCircles ?? [], bindings: daily?.personBindings ?? PersonRecipientBindings()
        ).boundCount
        return count > 0 ? String(localized: "\(count) people") : String(localized: "Not set", table: "Settings")
    }

    private var memoriesAndDailySection: some View {
        Section {
            NavigationLink(value: Subpage.personBindings) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text("Who photos auto-send to", tableName: "Settings").font(.body).foregroundStyle(Paper.ink)
                        Spacer(minLength: 8)
                        Text(verbatim: personBindingSummary).font(.subheadline).foregroundStyle(Paper.muted).monospacedDigit().lineLimit(1)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Who photos auto-send to", tableName: "Settings").font(.body).foregroundStyle(Paper.ink).fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: personBindingSummary).font(.subheadline).foregroundStyle(Paper.muted).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier(Self.personBindingsAccessibilityIdentifier)
            .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
        } header: {
            Text("Memories & Daily", tableName: "Settings")
                .font(.footnote.weight(.medium)).foregroundStyle(Paper.muted).textCase(nil).accessibilityAddTraits(.isHeader)
        } footer: {
            Text("Choose who gets a photo when you write a memory about someone.", tableName: "Settings")
                .font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true).textCase(nil)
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
        let translationState: PhoneLanguageTranslationPresentation.State =
            PhoneLanguageTranslationPresentation.state(for: translationSettings)
        return Section {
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
                .frame(minHeight: Self.languageRowMinHeight)
                .contentShape(Rectangle())
            }
            .tint(Paper.ink)
            .accessibilityIdentifier(Self.languageAccessibilityIdentifier)
            .listRowBackground(Paper.well)
            .listRowSeparatorTint(Paper.line)

            Toggle(
                isOn: Binding(
                    get: { translationSettings.isAutoTranslateEnabled },
                    set: { next in
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                            translationSettings.isAutoTranslateEnabled = next
                        }
                    }
                )
            ) {
                Text("Translate into my language", tableName: "Translation")
                    .font(.body)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: Self.languageRowMinHeight)
            .accessibilityIdentifier(Self.autoTranslateAccessibilityIdentifier)
            .listRowBackground(Paper.well)
            .listRowSeparatorTint(Paper.line)

            if translationState.showsDefaultEnginePicker {
                defaultTranslationEngineGroup(translationState)
                    .listRowBackground(Paper.well)
                    .listRowSeparatorTint(Paper.line)
            }
        } header: {
            sectionHeader("Language")
        } footer: {
            languageTranslationFooter(translationState)
        }
    }

    private func defaultTranslationEngineGroup(
        _ state: PhoneLanguageTranslationPresentation.State
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Default translation", tableName: "Translation")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
                .padding(.bottom, 2)

            translationEngineOptionRow(
                engine: .apple,
                title: String(localized: "Apple offline translation (Default)", table: "Translation"),
                isSelected: state.selectedEngine == .apple,
                isEnabled: state.isAppleSelectable,
                identifier: Self.defaultEngineAppleAccessibilityIdentifier
            )

            translationEngineOptionRow(
                engine: .cloudAI,
                title: String(localized: "My AI", table: "Translation"),
                isSelected: state.selectedEngine == .cloudAI,
                isEnabled: state.isCloudAISelectable,
                identifier: Self.defaultEngineCloudAIAccessibilityIdentifier
            )

            if state.showsAIConfigurationHint {
                let aiSectionTitle = String(localized: "Organize with AI")
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        String(
                            localized: "Set up a cloud model in \(aiSectionTitle) to use My AI.",
                            table: "Translation"
                        )
                    )
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)

                    Button {
                        openAISettings()
                    } label: {
                        Text("Set up AI", tableName: "Translation")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Paper.accent)
                            .frame(minHeight: PhoneMetrics.control, alignment: .leading)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier(Self.defaultEngineSetupAIAccessibilityIdentifier)
                }
                .padding(.leading, 32)
                .padding(.bottom, 2)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(Self.defaultEngineAIHintAccessibilityIdentifier)
            }
        }
        .padding(.vertical, 2)
    }

    private func translationEngineOptionRow(
        engine: TranslationDefaultEngine,
        title: String,
        isSelected: Bool,
        isEnabled: Bool,
        identifier: String
    ) -> some View {
        Button {
            guard isEnabled else { return }
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                PhoneLanguageTranslationPresentation.selectEngine(engine, in: translationSettings)
            }
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.body)
                    .foregroundStyle(isSelected ? Paper.accent : Paper.muted)
                    .frame(width: 20, alignment: .center)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body)
                    .foregroundStyle(isEnabled ? Paper.ink : Paper.muted)
                    // A button centres the lines of its label.
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .frame(minHeight: PhoneMetrics.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!isEnabled)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private func languageTranslationFooter(
        _ state: PhoneLanguageTranslationPresentation.State
    ) -> some View {
        if state.isAutoTranslateEnabled {
            VStack(alignment: .leading, spacing: 6) {
                Text(
                    "Automatically translates memories and replies your partner writes in another language. What you write stays as written.",
                    tableName: "Translation"
                )
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)

                if state.selectedEngine == .cloudAI {
                    PaperStatus(
                        .done,
                        String(
                            localized: "Uses your configured AI service automatically for your partner's memories, replies and chapter names.",
                            table: "Translation"
                        )
                    )
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(Self.autoTranslateStatusAccessibilityIdentifier)
                } else {
                    PaperStatus(
                        .done,
                        String(
                            localized: "Uses Apple offline translation by default. Touch and hold any item to refine with your AI.",
                            table: "Translation"
                        )
                    )
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(Self.autoTranslateStatusAccessibilityIdentifier)
                }
            }
            .textCase(nil)
        } else {
            Text(
                "Automatic translation is off. Memories and replies stay in their original language (you can still touch and hold to translate with AI).",
                tableName: "Translation"
            )
            .font(.footnote)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .textCase(nil)
            .accessibilityIdentifier(Self.autoTranslateStatusAccessibilityIdentifier)
        }
    }

    func openAppLanguageSettings() {
        if let onOpenAppSettings {
            onOpenAppSettings()
            return
        }
        guard let url = Self.appSettingsURL else { return }
        UIApplication.shared.open(url)
    }

    func openAISettings() {
        if let onOpenAISettings {
            onOpenAISettings()
            return
        }
        if path.last != .aiModel {
            path.append(.aiModel)
        }
    }

    static func cloudFootprintCaption(bytes: Int64) -> String {
        let size: String = CloudSyncFootprint.formattedSize(bytes: bytes)
        return String(
            localized: "iCloud sync cache: \(size) · Managed automatically; full-resolution originals stay in Apple Photos.",
            table: "Settings"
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

    private var weatherSection: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { weatherEnabled },
                    set: { next in
                        WeatherSettings.setEnabled(next, in: weatherDefaults)
                        weatherEnabled = WeatherSettings.isEnabled(in: weatherDefaults, arguments: weatherArguments)
                    }
                )
            ) {
                Text("Show weather for the day", tableName: "Settings")
                    .font(.body)
                    .foregroundStyle(Paper.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: Self.languageRowMinHeight)
            .accessibilityIdentifier(Self.weatherEnabledAccessibilityIdentifier)
            .listRowBackground(Paper.well)
            .listRowSeparatorTint(Paper.line)
        } header: {
            Text("Weather", tableName: "Settings")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .textCase(nil)
                .accessibilityAddTraits(.isHeader)
        } footer: {
            Text(
                "To show the weather, Moments sends a rough location (about 10 km) to Apple.",
                tableName: "Settings"
            )
            .font(.footnote)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .textCase(nil)
            .accessibilityIdentifier(Self.weatherNoteAccessibilityIdentifier)
        }
    }

    static func isWidgetLockScreenToggleEnabled(for writer: WidgetSnapshotWriter) -> Bool {
        writer.isAvailable
    }

    private var widgetsSection: some View {
        let widgetsAvailable = Self.isWidgetLockScreenToggleEnabled(for: widgetWriter)
        return Section {
            Toggle(
                isOn: Binding(
                    get: { widgetsAvailable ? alwaysHideWidgetLockScreenText : false },
                    set: { next in
                        guard widgetsAvailable else { return }
                        widgetWriter.setAlwaysHideTextOnLockScreen(next)
                        alwaysHideWidgetLockScreenText = widgetWriter.alwaysHideTextOnLockScreen
                    }
                )
            ) {
                Text("Always hide memory text on Lock Screen", tableName: "Settings")
                    .font(.body)
                    .foregroundStyle(widgetsAvailable ? Paper.ink : Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(!widgetsAvailable)
            .frame(minHeight: Self.languageRowMinHeight)
            .accessibilityIdentifier(Self.widgetLockScreenHideAccessibilityIdentifier)
            .listRowBackground(Paper.well)
            .listRowSeparatorTint(Paper.line)
        } header: {
            Text("Widgets", tableName: "Settings")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
                .textCase(nil)
                .accessibilityAddTraits(.isHeader)
        } footer: {
            Text(
                widgetsAvailable
                    ? "By default, Lock Screen widgets hide private text while locked and reveal it after unlocking. Turn this on to keep memory text hidden on the Lock Screen even after unlocking."
                    : "Widgets aren't available in this copy",
                tableName: "Settings"
            )
            .font(.footnote)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .textCase(nil)
            .accessibilityIdentifier(Self.widgetLockScreenNoteAccessibilityIdentifier)
        }
    }

    private func aboutSection(_ model: PhoneSettingsRule.Presentation) -> some View {
        Section {
            ViewThatFits(in: .horizontal) {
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
                VStack(alignment: .leading, spacing: 4) {
                    Text("Version")
                        .font(.body)
                        .foregroundStyle(Paper.ink)
                    Text(verbatim: model.versionText)
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(Paper.muted)
                }
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.version")
            .listRowBackground(Paper.well)
            .listRowSeparatorTint(Paper.line)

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
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .tint(Paper.ink)
            .accessibilityIdentifier("settings.sendDiagnostics")
            .listRowBackground(Paper.well)
            .listRowSeparatorTint(Paper.line)
        } header: {
            sectionHeader("About")
        } footer: {
            sectionFooter("Notifications and language follow your iPhone's Settings.")
        }
    }

    // MARK: - Helpers

    private func sectionHeader(_ titleKey: LocalizedStringKey) -> some View {
        Text(titleKey)
            .font(.footnote.weight(.medium))
            .foregroundStyle(Paper.muted)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }

    private func sectionFooter(_ textKey: LocalizedStringKey, tableName: String? = nil) -> some View {
        Text(textKey, tableName: tableName)
            .font(.footnote)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .textCase(nil)
    }

    private func partnerHeadingText(_ heading: PhoneSettingsRule.PartnerHeading) -> String {
        switch heading {
        case .partner(let name):
            name ?? String(localized: "Your partner")
        case .invitationSent:
            String(localized: "Invitation sent")
        case .noSharedChapters:
            String(localized: "Record together")
        case .signInToICloud:
            String(localized: "Sign in to iCloud first")
        case .unavailableInThisBuild:
            String(localized: "Sharing isn't available in this copy")
        case .checking:
            String(localized: "Waiting")
        }
    }

    private func partnerSubtitleText(_ model: PhoneSettingsRule.Presentation) -> String? {
        switch model.partnerSubtitle {
        case .sharedChapters(let count):
            // Counts go through String(localized:) so the catalog's "%lld" entry matches.
            return String(localized: "Shares \(count) chapters")
        case .joining:
            return String(localized: "Joining the shared chapters. The photos appear here in a moment.")
        case .none:
            if model.partnerHeading == .noSharedChapters {
                return String(localized: "Choose chapters to invite your partner on this iPhone", table: "Settings")
            }
            return nil
        }
    }

    static func syncSummaryText(_ status: PhoneSettingsRule.SyncStatus) -> String {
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
        path.append(.diagnostics(ShownDiagnosticsReport(report: report)))
    }
}

/// One opening of the diagnostics subpage.
private struct ShownDiagnosticsReport: Identifiable, Hashable {
    let id = UUID()
    let report: DiagnosticsReport

    static func == (lhs: ShownDiagnosticsReport, rhs: ShownDiagnosticsReport) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
