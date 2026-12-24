import MomentsCore
import SwiftUI

/// Presentation rules for Mac AI Settings: when Apple Intelligence is
/// unavailable on the host Mac hardware/OS, collapse the dead grayed-out
/// on-device placeholder row and show the usable custom model fields directly.
enum AISettingsPresentation {
    struct Display: Equatable {
        let showsModelPicker: Bool
        let effectiveEngine: AIEngine
        let showsOnDeviceUnavailablePlaceholder: Bool
    }

    static func display(
        onDeviceUnavailableReason: String?,
        storedEngine: AIEngine
    ) -> Display {
        guard onDeviceUnavailableReason == nil else {
            return Display(
                showsModelPicker: false,
                effectiveEngine: .cloud,
                showsOnDeviceUnavailablePlaceholder: false
            )
        }
        return Display(
            showsModelPicker: true,
            effectiveEngine: storedEngine,
            showsOnDeviceUnavailablePlaceholder: false
        )
    }
}

/// AI organizing, in a few rows: on or off, which model, and for a custom
/// model its address, name and key. On by default with the on-device model;
/// a custom model is whatever service the person points it at. Only
/// sections, so it can sit in any settings Form.
struct AISettingsSections: View {
    /// Which time Settings is open (`SettingsView` counts its closings), to
    /// tell it opening again from this section's first row coming back
    /// into sight.
    var opening = 0
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var enabled = true
    @AppStorage(AISettings.engineKey, store: AISettings.store) private var engineRaw = AISettings.defaultEngine.rawValue
    @AppStorage(AISettings.modelKey, store: AISettings.store) private var model = ""
    @AppStorage(AISettings.baseURLKey, store: AISettings.store) private var baseURL = ""
    @AppStorage(AISettings.providerIDKey, store: AISettings.store) private var providerID = ""
    @AppStorage(AISettings.presetIDKey, store: AISettings.store) private var presetID = ""
    @AppStorage(AISettings.reasoningEffortKey, store: AISettings.store) private var reasoningEffortRaw = ""
    @State private var apiKey = ""
    /// Only a key the person typed is ever written, so a failed keychain read
    /// can't erase the stored key.
    @State private var keyEdited = false
    /// The custom model's key in the keychain and the host it was typed
    /// for: the key box shows it only while the address is on that host
    /// (12-05 review, item 25).
    @State private var keptKey: String?
    @State private var keptHost: String?
    /// What the person changed since Settings opened or last asked the
    /// model: it is asked by itself only once the address, the model and
    /// the key are all new, or AI was just turned on or the custom model
    /// chosen; otherwise when the person clicks Test connection (12-05
    /// review, item 25).
    @State private var edits = AIKeyGuard.Edits()
    /// The connection test under way, in a task of its own: a grouped Form
    /// drops the rows it doesn't show, and with them their tasks, so
    /// scrolling away from where it started doesn't stop it. An edit does.
    @State private var testRun: Task<Void, Never>?
    /// Model list fetch task for `/v1/models` (or provider equivalent).
    @State private var modelFetchRun: Task<Void, Never>?
    @State private var fetchedModels: [AIModelOption] = []
    @State private var modelFetchState: ModelFetchState = .idle
    @State private var manualModelEntry = false
    /// Unconfirmed shared-prefix key pasted via `PasteButton` (`sk-sp-`, `sk-cp-`, `tp-`, `bce-v3/`):
    /// held only in memory until the person confirms which provider it belongs to.
    @State private var pendingSharedPrefixMatch: AIKeyPrefixMatch?
    @State private var pendingSharedPrefixKey: String?
    /// Tests started here, to tell a check that waited out typing from a
    /// test clicked meanwhile.
    @State private var testsStarted = 0
    /// The `opening` this section last started afresh for.
    @State private var openingShown: Int?
    /// The throttle has heard of every edit here (`AIThrottle`): saving the
    /// key tells it, and so do the connection test, a whole setup left
    /// untested, and closing Settings first.
    @State private var throttleHeard = true
    @State private var status: ConnectionStatus = .idle
    @State private var showsDetails = false
    /// AI on or off and which model, as last checked, to tell a switch from
    /// Settings opening.
    @State private var seenSetup: String?

    private enum ConnectionStatus: Equatable {
        case idle
        case incomplete
        case testing
        case connected
        case failed(AIFailure)
    }

    private enum ModelFetchState: Equatable {
        case idle
        case loading
        case failed(String)
    }

    /// Tests in a row for a failure that comes right by itself (no network,
    /// too many requests, the service's own trouble): the first and two more.
    private static let attempts = 3

    private var engine: AIEngine {
        AIEngine(rawValue: engineRaw) ?? .onDevice
    }

    private var presentation: AISettingsPresentation.Display {
        AISettingsPresentation.display(
            onDeviceUnavailableReason: AppleOnDeviceOrganizer.unavailableReason(),
            storedEngine: engine
        )
    }

    private var reasoningCapability: AIReasoningCapability {
        AIReasoning.capability(baseURL: baseURL, model: model)
    }

    private var selectedPreset: AIProviderPreset? {
        AIProviderCatalog.resolvePreset(
            providerID: providerID.isEmpty ? nil : providerID,
            presetID: presetID.isEmpty ? nil : presetID,
            baseURL: baseURL
        )
    }

    private var awaitingSharedPrefixConfirmation: Bool {
        pendingSharedPrefixMatch != nil
    }

    private var canFetchModels: Bool {
        !awaitingSharedPrefixConfirmation
            && Self.looksLikeAddress(baseURL)
            && !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Section {
            Toggle(String(localized: "Organize memories with AI after you write"), isOn: $enabled)
                .accessibilityIdentifier("settings.ai-enabled")
                // Where "Go to Settings" under a memory leads.
                .id(SettingsJump.ai)
                // On one row, not the Section: a Form applies a Section's
                // modifiers to each of its rows.
                .onAppear {
                    AISettings.moveOldAnthropicSetup()
                    AISettings.tieKeptKey()
                    // A key typed while this row was out of sight (scrolled
                    // away, so the form dropped it) is kept before the box
                    // is read again.
                    storeKey()
                    AISettings.syncWithKeychain()
                    if case .found(let key) = AIKeychain.lookup(for: .openAICompatible) { keptKey = key } else { keptKey = nil }
                    let current = AISettings.load()
                    keptHost = current.keyHost
                    apiKey = AIKeyGuard.keyShown(kept: keptKey, keyHost: keptHost, address: current.baseURL)
                    keyEdited = false
                    if let resolved = current.resolvedPreset {
                        if presetID != resolved.id { presetID = resolved.id }
                        if providerID != resolved.providerID { providerID = resolved.providerID }
                    }
                    // Settings opened again, not this row back in sight:
                    // nothing changed yet, and a result from before goes.
                    if openingShown != opening {
                        openingShown = opening
                        pendingSharedPrefixMatch = nil
                        pendingSharedPrefixKey = nil
                        edits.appeared()
                        if status != .testing { stopTest() }
                    }
                }
                .onDisappear {
                    stopModelFetch()
                    storeKey()
                    AISettings.syncMetadataToKeychain(
                        address: baseURL,
                        model: model,
                        reasoningEffort: reasoningEffortRaw,
                        providerID: providerID,
                        presetID: presetID
                    )
                    // Closed before the throttle heard of an edit: it
                    // hears of it now, or the key before would stay its
                    // service's.
                    if !throttleHeard { tellTheThrottle() }
                }
                // Saves the key and checks the connection once typing
                // settles; a newer edit cancels the wait.
                .task(id: "\(enabled)|\(engineRaw)|\(baseURL)|\(model)|\(apiKey)") { await checkConnection() }
            if enabled {
                if presentation.showsModelPicker {
                    Picker(String(localized: "Model"), selection: $engineRaw) {
                        Text(String(localized: "On this Mac")).tag(AIEngine.onDevice.rawValue)
                        Text(String(localized: "Custom")).tag(AIEngine.cloud.rawValue)
                    }
                    .pickerStyle(.segmented)
                    // Another model: a test or model fetch of the custom one stops,
                    // even with the first row out of sight.
                    .onChange(of: engineRaw) {
                        stopTest()
                        stopModelFetch()
                    }
                    .accessibilityIdentifier("settings.ai-engine")
                }
                switch presentation.effectiveEngine {
                case .onDevice:
                    LabeledContent(String(localized: "Status")) {
                        VStack(alignment: .trailing, spacing: 2) {
                            PaperStatus(.done, String(localized: "Ready"))
                            LastOrganizeFailureStatus()
                        }
                    }
                    .font(.callout)
                case .cloud:
                    Picker(String(localized: "Provider"), selection: presetBinding) {
                        Text(String(localized: "Custom")).tag("")
                        Section(String(localized: "China plans & APIs")) {
                            ForEach(AIProviderCatalog.chinaPresets) { preset in
                                Text(preset.localizedDisplayTitle).tag(preset.id)
                            }
                        }
                        Section(String(localized: "International APIs")) {
                            ForEach(AIProviderCatalog.internationalPresets) { preset in
                                Text(preset.localizedDisplayTitle).tag(preset.id)
                            }
                        }
                    }
                    .accessibilityIdentifier("settings.ai-provider")
                    if let preset = selectedPreset {
                        VStack(alignment: .leading, spacing: 4) {
                            Link(String(localized: "Open API console"), destination: preset.consoleURL)
                                .font(.callout)
                                .foregroundStyle(Paper.accent)
                                .accessibilityIdentifier("settings.ai-console")
                            if let notice = preset.termsNotice {
                                Text(notice.localizedMessage)
                                    .font(.caption)
                                    .foregroundStyle(Paper.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !preset.supportsVision {
                                Text(String(localized: "Text only. Picking a chapter cover needs a vision-capable model."))
                                    .font(.caption)
                                    .foregroundStyle(Paper.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    TextField(String(localized: "Address"), text: edited($baseURL, as: .address), prompt: Text(verbatim: "https://example.com/v1"))
                        .accessibilityIdentifier("settings.ai-address")
                    LabeledContent(String(localized: "API key")) {
                        HStack(spacing: 8) {
                            SecureField(String(localized: "API key"), text: Binding(
                                get: { apiKey },
                                set: { (typed: String) in
                                    // Focus writes back the same key: not a change.
                                    guard typed != apiKey else { return }
                                    stopModelFetch()
                                    pendingSharedPrefixMatch = nil
                                    pendingSharedPrefixKey = nil
                                    apiKey = typed
                                    keyEdited = true
                                    markEdited(.key)
                                }
                            ))
                            .labelsHidden()
                            .onSubmit {
                                storeKey()
                                if canFetchModels, model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    startModelFetch()
                                }
                            }
                            // Here too: the form drops rows it doesn't show, so the
                            // first row may be gone already when Settings closes.
                            .onDisappear {
                                stopModelFetch()
                                storeKey()
                                AISettings.syncMetadataToKeychain(
                                    address: baseURL,
                                    model: model,
                                    reasoningEffort: reasoningEffortRaw,
                                    providerID: providerID,
                                    presetID: presetID
                                )
                                if !throttleHeard { tellTheThrottle() }
                            }
                            .accessibilityIdentifier("settings.ai-key")
                            PasteButton(payloadType: String.self) { items in
                                handlePastedKey(items)
                            }
                            .controlSize(.small)
                            .accessibilityIdentifier("settings.ai-paste-key")
                        }
                    }
                    if let pendingMatch = pendingSharedPrefixMatch {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(String(localized: "Choose which provider this key belongs to before saving or connecting."))
                                .font(.caption)
                                .foregroundStyle(Paper.muted)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(pendingMatch.candidates) { candidate in
                                Button(candidate.localizedDisplayTitle) {
                                    confirmSharedPrefixPreset(candidate)
                                }
                                .buttonStyle(.link)
                                .foregroundStyle(Paper.accent)
                                .font(.callout)
                                .accessibilityIdentifier("settings.ai-confirm-preset.\(candidate.id)")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("settings.ai-shared-prefix-confirm")
                    }
                    if !fetchedModels.isEmpty, !manualModelEntry {
                        Picker(String(localized: "Model name"), selection: modelPickerBinding) {
                            if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(String(localized: "Select a model")).tag("")
                            } else if !fetchedModels.contains(where: { $0.id == model }) {
                                Text(verbatim: model).tag(model)
                            }
                            ForEach(fetchedModels) { option in
                                Text(verbatim: option.label).tag(option.id)
                            }
                        }
                        .accessibilityIdentifier("settings.ai-model-picker")
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 12) {
                                if modelFetchState == .loading {
                                    WaitingLine(text: String(localized: "Fetching models…"))
                                        .font(.callout)
                                } else {
                                    Button(String(localized: "Refresh models")) { startModelFetch() }
                                        .buttonStyle(.link)
                                        .foregroundStyle(Paper.accent)
                                        .font(.callout)
                                        .disabled(!canFetchModels)
                                        .accessibilityIdentifier("settings.ai-fetch-models")
                                }
                                Button(String(localized: "Enter manually")) { manualModelEntry = true }
                                    .buttonStyle(.link)
                                    .foregroundStyle(Paper.muted)
                                    .font(.callout)
                                    .accessibilityIdentifier("settings.ai-manual-model")
                            }
                            if case .failed(let message) = modelFetchState {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(Paper.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("settings.ai-model-fetch-error")
                            }
                        }
                    } else {
                        TextField(String(localized: "Model name"), text: edited($model, as: .model), prompt: Text(verbatim: "model-name"))
                            .accessibilityIdentifier("settings.ai-model")
                        if canFetchModels || modelFetchState != .idle || !fetchedModels.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 12) {
                                    if modelFetchState == .loading {
                                        WaitingLine(text: String(localized: "Fetching models…"))
                                            .font(.callout)
                                    } else if canFetchModels {
                                        Button(String(localized: "Fetch models")) { startModelFetch() }
                                            .buttonStyle(.link)
                                            .foregroundStyle(Paper.accent)
                                            .font(.callout)
                                            .accessibilityIdentifier("settings.ai-fetch-models")
                                    }
                                    if !fetchedModels.isEmpty {
                                        Button(String(localized: "Choose from list")) { manualModelEntry = false }
                                            .buttonStyle(.link)
                                            .foregroundStyle(Paper.accent)
                                            .font(.callout)
                                    }
                                }
                                if case .failed(let message) = modelFetchState {
                                    Text(message)
                                        .font(.caption)
                                        .foregroundStyle(Paper.muted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    if reasoningCapability.supported, !reasoningCapability.options.isEmpty {
                        let capability = reasoningCapability
                        Picker(String(localized: "Reasoning effort"), selection: reasoningEffortBinding(for: capability)) {
                            ForEach(capability.options, id: \.self) { effort in
                                Text(AISettings.reasoningEffortLabel(for: effort, capability: capability))
                                    .tag(effort)
                            }
                        }
                        .accessibilityIdentifier("settings.ai-reasoning-effort")
                    }
                    LabeledContent(String(localized: "Status")) {
                        VStack(alignment: .trailing, spacing: 6) {
                            statusView
                            Button(String(localized: "Test connection")) { testClicked() }
                            .disabled(status == .testing)
                            .accessibilityIdentifier("settings.ai-test")
                        }
                    }
                    .font(.callout)
                    if case .failed(let failure) = status, !failure.details.isEmpty {
                        // The service's own words, for anyone helping. A
                        // button rather than a DisclosureGroup, whose triangle
                        // a grouped Form hangs outside the section's box,
                        // where clicks on it went nowhere.
                        Button {
                            showsDetails.toggle()
                        } label: {
                            Label(String(localized: "Details"), systemImage: showsDetails ? "chevron.down" : "chevron.right")
                                .labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.link)
                        .foregroundStyle(Paper.accent)
                        .font(.callout)
                        .accessibilityIdentifier("settings.ai-details-toggle")
                        if showsDetails {
                            Text(failure.details)
                                .font(.callout)
                                .foregroundStyle(Paper.muted)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("settings.ai-details")
                        }
                    }
                }
            }
        } footer: {
            Text(footer)
        }
    }

    /// Only a different value counts: a field that takes the focus (as the
    /// address does when Settings opens) writes back what it shows, which
    /// must not test the connection or replace the last failure shown.
    private func edited(_ binding: Binding<String>, as field: AIKeyGuard.Field) -> Binding<String> {
        Binding(get: { binding.wrappedValue }, set: { (typed: String) in
            guard typed != binding.wrappedValue else { return }
            // An address on another host, or a half-typed one, never gets
            // the key typed for this one: the box empties, and a key typed
            // in it but not kept yet goes with it (12-05 review, item 25).
            let anotherHost: Bool = field == .address && AIKeyGuard.changesHost(from: binding.wrappedValue, to: typed)
            if field == .address {
                let hadPendingSharedPrefix = pendingSharedPrefixMatch != nil
                resetFetchedModels()
                pendingSharedPrefixMatch = nil
                pendingSharedPrefixKey = nil
                if anotherHost || hadPendingSharedPrefix {
                    apiKey = AIKeyGuard.keyShown(kept: keptKey, keyHost: keptHost, address: typed)
                    keyEdited = false
                }
            }
            binding.wrappedValue = typed
            if field == .address {
                if let matched = AIProviderCatalog.preset(matchingBaseURL: typed) {
                    presetID = matched.id
                    providerID = matched.providerID
                } else {
                    presetID = ""
                    providerID = ""
                }
            }
            markEdited(field, toAnotherHost: anotherHost)
        })
    }

    private var presetBinding: Binding<String> {
        Binding(
            get: { selectedPreset?.id ?? "" },
            set: { nextID in
                if nextID.isEmpty {
                    presetID = ""
                    providerID = ""
                    pendingSharedPrefixMatch = nil
                    pendingSharedPrefixKey = nil
                    if !baseURL.isEmpty {
                        let anotherHost = AIKeyGuard.changesHost(from: baseURL, to: "")
                        resetFetchedModels()
                        if anotherHost {
                            apiKey = AIKeyGuard.keyShown(kept: keptKey, keyHost: keptHost, address: "")
                            keyEdited = false
                            model = ""
                        }
                        baseURL = ""
                        markEdited(.address, toAnotherHost: anotherHost)
                    }
                    return
                }
                guard let preset = AIProviderCatalog.preset(id: nextID) else { return }
                if let pending = pendingSharedPrefixMatch,
                   pending.candidates.contains(where: { $0.id == preset.id }) {
                    confirmSharedPrefixPreset(preset)
                    return
                }
                pendingSharedPrefixMatch = nil
                pendingSharedPrefixKey = nil
                let anotherHost = AIKeyGuard.changesHost(from: baseURL, to: preset.baseURL)
                presetID = preset.id
                providerID = preset.providerID
                if baseURL != preset.baseURL {
                    resetFetchedModels()
                    if anotherHost {
                        apiKey = AIKeyGuard.keyShown(kept: keptKey, keyHost: keptHost, address: preset.baseURL)
                        keyEdited = false
                        model = ""
                    }
                    baseURL = preset.baseURL
                    markEdited(.address, toAnotherHost: anotherHost)
                }
                if !anotherHost, canFetchModels {
                    AISettings.syncMetadataToKeychain(
                        address: baseURL,
                        model: model,
                        reasoningEffort: reasoningEffortRaw,
                        providerID: providerID,
                        presetID: presetID
                    )
                }
            }
        )
    }

    private var modelPickerBinding: Binding<String> {
        Binding(
            get: { model },
            set: { next in
                guard next != model else { return }
                model = next
                markEdited(.model)
                AISettings.syncMetadataToKeychain(
                    address: baseURL,
                    model: model,
                    reasoningEffort: reasoningEffortRaw,
                    providerID: providerID,
                    presetID: presetID
                )
            }
        )
    }

    private func handlePastedKey(_ items: [String]) {
        guard let raw = items.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              let action = AIProviderCatalog.planPastedKey(
                  raw,
                  currentBaseURL: baseURL,
                  currentPresetID: selectedPreset?.id
              ) else {
            return
        }
        switch action {
        case .confirmSharedPrefix(let match):
            // Never save to Keychain or send to a guessed third-party domain before confirmation.
            stopTest()
            stopModelFetch()
            pendingSharedPrefixMatch = match
            pendingSharedPrefixKey = raw
            apiKey = raw
            keyEdited = false
        case .applyPreset(let preset):
            pendingSharedPrefixMatch = nil
            pendingSharedPrefixKey = nil
            let anotherHost = AIKeyGuard.changesHost(from: baseURL, to: preset.baseURL)
            presetID = preset.id
            providerID = preset.providerID
            if baseURL != preset.baseURL {
                resetFetchedModels()
                if anotherHost { model = "" }
                baseURL = preset.baseURL
                markEdited(.address, toAnotherHost: anotherHost)
            }
            apiKey = raw
            keyEdited = true
            markEdited(.key)
            storeKey()
            if canFetchModels {
                startModelFetch()
            }
        case .keepCurrentAddress:
            pendingSharedPrefixMatch = nil
            pendingSharedPrefixKey = nil
            stopModelFetch()
            apiKey = raw
            keyEdited = true
            markEdited(.key)
            storeKey()
            if canFetchModels {
                startModelFetch()
            }
        }
    }

    private func confirmSharedPrefixPreset(_ preset: AIProviderPreset) {
        let confirmedKey = pendingSharedPrefixKey ?? apiKey
        pendingSharedPrefixMatch = nil
        pendingSharedPrefixKey = nil
        let anotherHost = AIKeyGuard.changesHost(from: baseURL, to: preset.baseURL)
        presetID = preset.id
        providerID = preset.providerID
        if baseURL != preset.baseURL {
            resetFetchedModels()
            if anotherHost { model = "" }
            baseURL = preset.baseURL
            markEdited(.address, toAnotherHost: anotherHost)
        }
        apiKey = confirmedKey
        keyEdited = true
        markEdited(.key)
        storeKey()
        if canFetchModels {
            startModelFetch()
        }
    }

    private func startModelFetch() {
        guard canFetchModels else { return }
        let targetBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        modelFetchRun?.cancel()
        modelFetchState = .loading
        modelFetchRun = Task {
            do {
                let models = try await AIModelListFetcher.fetch(baseURL: targetBaseURL, apiKey: targetKey) { request in
                    try await AIConnection.testing.data(for: request)
                }
                guard !Task.isCancelled,
                      presentation.effectiveEngine == .cloud,
                      !awaitingSharedPrefixConfirmation,
                      baseURL.trimmingCharacters(in: .whitespacesAndNewlines) == targetBaseURL,
                      apiKey.trimmingCharacters(in: .whitespacesAndNewlines) == targetKey else { return }
                fetchedModels = models
                modelFetchState = .idle
                if !models.isEmpty {
                    manualModelEntry = false
                    if let first = AISettings.modelToFillIn(from: models, model: model, address: baseURL) {
                        model = first
                        markEdited(.model)
                        AISettings.syncMetadataToKeychain(
                            address: baseURL,
                            model: model,
                            reasoningEffort: reasoningEffortRaw,
                            providerID: providerID,
                            presetID: presetID
                        )
                    }
                } else {
                    modelFetchState = .failed(String(localized: "Couldn't load the model list. You can enter the model name manually."))
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      presentation.effectiveEngine == .cloud,
                      !awaitingSharedPrefixConfirmation,
                      baseURL.trimmingCharacters(in: .whitespacesAndNewlines) == targetBaseURL,
                      apiKey.trimmingCharacters(in: .whitespacesAndNewlines) == targetKey else { return }
                let failure = (try? AIFailure.reading(error)) ?? AIFailure(.other)
                let message: String
                switch failure.kind {
                case .badKey, .addressNotFound, .regionNotServed, .offline, .insecureAddress:
                    message = failure.message
                default:
                    message = String(localized: "Couldn't load the model list. You can enter the model name manually.")
                }
                modelFetchState = .failed(message)
            }
        }
    }

    private func stopModelFetch() {
        modelFetchRun?.cancel()
        modelFetchRun = nil
        if modelFetchState == .loading { modelFetchState = .idle }
    }

    private func resetFetchedModels() {
        stopModelFetch()
        fetchedModels = []
        modelFetchState = .idle
        manualModelEntry = false
    }

    /// What the person types here is the custom model from now on, even if
    /// an old Anthropic setup could not be moved over yet.
    private func markEdited(_ field: AIKeyGuard.Field, toAnotherHost: Bool = false) {
        edits.changed(field, toAnotherHost: toAnotherHost)
        // No model to fill in: a new key for a new address is all there is.
        if field == .key, AISettings.keySettlesModel(address: baseURL, model: model, key: apiKey) { edits.changed(.model) }
        // A switch not checked yet (its row out of sight) is settled too:
        // the fields say when.
        seenSetup = "\(enabled)|\(engineRaw)"
        throttleHeard = false
        // Any edit here starts over.
        stopTest()
        AISettings.store.set(CloudProvider.openAICompatible.rawValue, forKey: AISettings.providerKey)
    }

    private var footer: String {
        let words = String(localized: "Your words are never changed. What AI adds is marked AI and can be undone.")
        guard enabled else { return words }
        switch presentation.effectiveEngine {
        case .onDevice:
            return String(localized: "Runs on this Mac when it can, and then your words never leave it. When it can't, a custom model is used if you set one up.") + " " + words
        case .cloud:
            return String(localized: "Organizing a memory sends only the words you wrote, the photo's date and its place name; telling a chapter's kind also sends a short description (its name, even if your partner chose it, its dates, how many photos, the city, how far from home, roughly what the photos show) and the memories and replies written on it, including the ones marked “Not in Daily”, and your partner's too if the chapter is shared; choosing a chapter's cover sends up to 12 of its photos made small (512 pixels on the long side) and the words written on it, yours and your partner's. Never the originals or GPS coordinates.", table: "Settings")
                + " " + String(localized: "Drawing a chapter's film also sends scaled-down photos, the words you and your partner wrote, the chapter name either of you chose and who is in the photos; the page says so before “Start Drawing”.", table: "Settings")
                + " " + String(localized: "When you choose “My AI” for automatic translation, Moments sends your partner’s memories and replies, and the chapter names they chose, to the AI service you set up. It sends only the text, the languages and terms to keep unchanged. Refining one translation may also include how you address each other, nearby replies on the same photo and a general place name, or the chapter's name when no place is known. Photos, GPS coordinates and your people list are never sent.", table: "Settings")
                + " " + String(localized: "The key is kept in your Mac's keychain.") + " " + words
        }
    }

    @ViewBuilder
    private var statusView: some View {
        switch status {
        case .idle:
            // Nothing tested now: the last time words couldn't be organized.
            LastOrganizeFailureStatus()
        case .incomplete:
            Text(String(localized: "Fill in the address, model name and API key.")).foregroundStyle(Paper.muted)
                .accessibilityIdentifier("settings.ai-status")
        case .testing:
            WaitingLine(text: String(localized: "Testing…"))
                .accessibilityIdentifier("settings.ai-status")
        case .connected:
            PaperStatus(.done, String(localized: "Connected."))
                .accessibilityIdentifier("settings.ai-status")
        case .failed(let failure):
            // A clock when Moments tries again by itself, a triangle when
            // the person has to change something.
            PaperStatus(failure.fixesItself ? .waiting : .problem, failure.message)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.ai-status")
        }
    }

    private func storeKey() {
        guard keyEdited, !awaitingSharedPrefixConfirmation else { return }
        // A box left empty that showed no key clears none: the key kept is
        // another host's, out of sight.
        if apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           AIKeyGuard.keyShown(kept: keptKey, keyHost: keptHost, address: baseURL).isEmpty {
            keyEdited = false
            return
        }
        // Tied to the host it was typed for (12-05 review, item 25), and
        // stored together with the address and model in iCloud Keychain.
        if AISettings.keepKey(
            apiKey,
            forAddress: baseURL,
            model: model,
            reasoningEffort: reasoningEffortRaw,
            providerID: providerID,
            presetID: presetID
        ) {
            let trimmed: String = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            keptKey = trimmed.isEmpty ? nil : trimmed
            keptHost = AISettings.load().keyHost
        }
        keyEdited = false
        // Before anything can ask with it: tested or not, the key saved is
        // its service's from now on.
        tellTheThrottle()
        NotificationCenter.default.post(name: .aiKeySaved, object: nil)
    }

    /// Tells the throttle of the setup here now (`AIThrottle`); told again
    /// unchanged, what its service has out still counts.
    private func tellTheThrottle() {
        throttleHeard = true
        let setUp = customSetUp()
        Task { await AIThrottle.shared.forget(setUp: setUp) }
    }

    /// Once typing settles: saves the key, and asks the model by itself
    /// when the setup is whole and new enough (`AIKeyGuard.Edits`).
    private func checkConnection() async {
        let activeEngine = presentation.effectiveEngine
        let setup = "\(enabled)|\(activeEngine.rawValue)"
        let switched = seenSetup.map { $0 != setup } ?? false
        seenSetup = setup
        guard enabled, activeEngine == .cloud else {
            edits.settleSwitch()
            stopTest()
            status = .idle
            // Switched to the on-device model, and it can run here: words
            // kept from failed tries go to it.
            if switched, enabled, activeEngine == .onDevice, AppleOnDeviceOrganizer.unavailableReason() == nil {
                AISettings.noteSetupWorks()
            }
            return
        }
        // Wait for typing or pasting to settle.
        let testsBefore = testsStarted
        do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
        // A test was clicked meanwhile (it kept the key and says what it
        // found), or one's progress or result is on show with nothing
        // edited since (the first row came back into sight): left be.
        guard testsStarted == testsBefore, testRun == nil else { return }
        guard !awaitingSharedPrefixConfirmation else { return }
        // Turning AI on or choosing the custom model is a change too: a
        // setup already filled in is tested, and words kept from failed
        // tries go once it answers. Its key is still with the host it was
        // typed for. An edit before this settles it instead.
        if switched { edits.switched() }
        storeKey()
        AISettings.syncMetadataToKeychain(
            address: baseURL,
            model: model,
            reasoningEffort: reasoningEffortRaw,
            providerID: providerID,
            presetID: presetID
        )
        guard setupFilledIn else {
            // Not tested (an address the test won't try, say), but a whole
            // setup all the same: the throttle hears of it now.
            if !throttleHeard, customSetUp() != nil { tellTheThrottle() }
            // A switch to a setup not filled in tests nothing later.
            edits.settleSwitch()
            status = .incomplete
            return
        }
        // Never by itself after a change to one or two fields: a half-typed
        // address must not receive the key (12-05 review, item 25).
        guard edits.asksByItself else {
            // Not tested until Test connection is clicked, but a whole
            // setup all the same: the throttle hears of it now.
            if !throttleHeard, customSetUp() != nil { tellTheThrottle() }
            status = .idle
            return
        }
        startTest()
    }

    /// Test connection: asks the model now, with the setup as it is here.
    private func testClicked() {
        guard !awaitingSharedPrefixConfirmation else {
            status = .incomplete
            return
        }
        storeKey()
        AISettings.syncMetadataToKeychain(
            address: baseURL,
            model: model,
            reasoningEffort: reasoningEffortRaw,
            providerID: providerID,
            presetID: presetID
        )
        guard setupFilledIn else {
            if !throttleHeard, customSetUp() != nil { tellTheThrottle() }
            status = .incomplete
            return
        }
        startTest()
    }

    private func reasoningEffortBinding(for capability: AIReasoningCapability) -> Binding<AIReasoningEffort> {
        Binding(
            get: {
                AIReasoning.effectiveEffort(baseURL: baseURL, model: model, stored: reasoningEffortRaw)
                    ?? capability.recommended
                    ?? capability.options[0]
            },
            set: { next in
                let nextRaw = next == capability.recommended ? "" : next.rawValue
                guard nextRaw != reasoningEffortRaw else { return }
                reasoningEffortRaw = nextRaw
                throttleHeard = false
                stopTest()
                AISettings.syncMetadataToKeychain(
                    address: baseURL,
                    model: model,
                    reasoningEffort: nextRaw,
                    providerID: providerID,
                    presetID: presetID
                )
            }
        )
    }

    /// The address, the model and the key all there, and an address the
    /// test will try.
    private var setupFilledIn: Bool {
        AISettings.isFilledIn(address: baseURL, model: model, key: apiKey) && Self.looksLikeAddress(baseURL)
    }

    private func startTest() {
        // Asked now: from here on, a change to one or two fields waits for
        // Test connection again.
        edits.asked()
        testsStarted += 1
        testRun?.cancel()
        throttleHeard = true
        status = .testing
        testRun = Task { await runTest() }
    }

    /// A test under way, or waiting to try again, stops, and what it said
    /// goes with it.
    private func stopTest() {
        guard let run = testRun else { return }
        run.cancel()
        testRun = nil
        status = .idle
    }

    private func runTest() async {
        // The setup as it is now, for every attempt: a test goes on if
        // Settings closes, and never asks with what changed since.
        var settings = AISettings.load()
        settings.provider = .openAICompatible
        var organizer = NoteOrganizerFactory.cloudOrganizer(settings: settings, apiKey: AIKeychain.key(for:))
        organizer.wait = AIConnection.testingWait
        organizer.send = { request in try await AIConnection.testing.data(for: request) }
        let tested: AIEndpoint? = try? organizer.endpoint.get()
        // The throttle hears of the setup before the test asks it
        // (`AIThrottle`): every service starts over, or just its pace for
        // its own service set up again as it was, and the key set up now is
        // its service's: one a page read before the change is an old one.
        await AIThrottle.shared.forget(setUp: tested)
        guard !Task.isCancelled else { return }
        // A failure that comes right by itself is tested again after the
        // wait the service asked for (or 20 seconds); any edit here starts over.
        for attempt in 1...Self.attempts {
            let failure = await testOnce(organizer)
            guard !Task.isCancelled else { return }
            guard var failure else {
                status = .connected
                // Words kept from failed tries go now, and chapters the
                // model missed are judged again, while what was tested is
                // still the setup.
                if customSetUp() == tested { AISettings.noteSetupWorks() }
                return
            }
            MomentsLog.aiConnectionTestFailed(failure)
            let pause = attempt < Self.attempts ? failure.pauseBeforeAskingAgain() : nil
            // "Trying again in 20 seconds" only when this test does.
            if pause == nil { failure.retryAfter = nil }
            if status != .failed(failure) { showsDetails = false }
            status = .failed(failure)
            guard let pause else { return }
            do { try await Task.sleep(for: .seconds(pause)) } catch { return }
        }
    }

    /// The custom model as set up here now; nil while something is missing.
    private func customSetUp() -> AIEndpoint? {
        var settings = AISettings.load()
        settings.provider = .openAICompatible
        return try? NoteOrganizerFactory.cloudEndpoint(settings: settings).get()
    }

    /// Asks the custom model to organize a sample note, waiting half a
    /// minute at most: nil when it answered, otherwise why not.
    private func testOnce(_ organizer: CloudOrganizer) async -> AIFailure? {
        do {
            _ = try await organizer.organize(NoteOrganizerContext(noteText: String(localized: "The café by the river was quiet in the afternoon.")))
            return nil
        } catch {
            do {
                return try AIFailure.reading(error)
            } catch {
                // Cancelled by an edit: the caller sees that and says nothing.
                return Task.isCancelled ? nil : AIFailure(.other)
            }
        }
    }

    /// A whole web address: http or https and a host with a dot (or localhost).
    static func looksLikeAddress(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return false }
        return host.contains(".") || host == "localhost"
    }
}
