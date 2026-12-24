import MomentsCore
import SwiftUI

/// AI model setup sheet opened from Settings › Organize with AI › Model
/// (package S5; instant-save Option 3B in Item 85 A-19). Reads any custom setup
/// synced from the person's Mac via iCloud Keychain, and lets someone without
/// iCloud Keychain enter or update the address, model name and API key by hand.
/// Edits apply live via `@AppStorage` and commit cleanly on close, so only the
/// leading `×` close button is shown. Preserves item 25: a key is tied to the
/// host of the address it was typed for and never sent elsewhere.
struct PhoneAIModelSheet: View {
    /// Option 3B (Item 85 A-19): instant-save settings sheet with no redundant
    /// trailing `Done` submit button.
    static let showsTrailingDoneButton = false

    /// `true` when pushed inside `SettingsPage`'s `NavigationStack`; `false`
    /// when presented directly as a standalone sheet.
    var isPushed: Bool = false
    /// Called after `commitEdits()` finishes (e.g. during `onDisappear` after
    /// popping back to `SettingsPage`) so callers can reload dependent state.
    var onCommit: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var standalonePath: [Int] = []
    @AppStorage(AISettings.engineKey, store: AISettings.store) private var engineRaw = AISettings.defaultEngine.rawValue
    @AppStorage(AISettings.modelKey, store: AISettings.store) private var model = ""
    @AppStorage(AISettings.baseURLKey, store: AISettings.store) private var baseURL = ""
    @AppStorage(AISettings.providerIDKey, store: AISettings.store) private var providerID = ""
    @AppStorage(AISettings.presetIDKey, store: AISettings.store) private var presetID = ""
    @AppStorage(AISettings.reasoningEffortKey, store: AISettings.store) private var reasoningEffortRaw = ""

    @State private var apiKey = ""
    /// Only a key the person typed is ever written, so a failed keychain read
    /// cannot erase the stored key.
    @State private var keyEdited = false
    /// The custom model's key in the keychain and the host it was typed for:
    /// the key box shows it only while the address is on that host (item 25).
    @State private var keptKey: String?
    @State private var keptHost: String?
    @State private var throttleHeard = true
    @State private var status: ConnectionStatus = .idle
    @State private var showsDetails = false
    @State private var testRun: Task<Void, Never>?
    @State private var modelFetchRun: Task<Void, Never>?
    @State private var fetchedModels: [AIModelOption] = []
    @State private var modelFetchState: ModelFetchState = .idle
    @State private var manualModelEntry = false
    /// Unconfirmed shared-prefix key pasted via `PasteButton` (`sk-sp-`, `sk-cp-`, `tp-`, `bce-v3/`):
    /// held only in memory until the person confirms which provider it belongs to.
    @State private var pendingSharedPrefixMatch: AIKeyPrefixMatch?
    @State private var pendingSharedPrefixKey: String?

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

    private var engine: AIEngine {
        AIEngine(rawValue: engineRaw) ?? AISettings.defaultEngine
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
        if isPushed {
            modelContent
        } else {
            PhoneNavigationSheet(path: $standalonePath) {
                modelContent
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(role: .close) {
                                commitAndDismiss()
                            }
                            .accessibilityIdentifier("settings.ai-model.close")
                        }
                    }
            } destination: { (_: Int) in
                EmptyView()
            }
            .phoneSheetFillsScreen()
        }
    }

    private var modelContent: some View {
        List {
            Section {
                enginePicker
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            switch engine {
            case .onDevice:
                Section {
                    onDeviceStatusRow
                        .listRowBackground(Paper.well)
                        .listRowSeparatorTint(Paper.line)
                } footer: {
                    privacyFooter
                }
            case .cloud:
                Section {
                    customFieldRows
                        .listRowBackground(Paper.well)
                        .listRowSeparatorTint(Paper.line)
                }

                Section {
                    connectionTestSection
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                } footer: {
                    privacyFooter
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(Paper.raised.ignoresSafeArea())
        .navigationTitle("Model")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.ai-model-sheet")
        .onAppear {
            loadFromKeychain()
        }
        .onDisappear {
            stopModelFetch()
            commitEdits()
            apiKey = ""
            keyEdited = false
            stopTest()
        }
    }

    private var privacyFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Organizing a memory sends only the words you write, dates and place names, never photos. Drawing a chapter's film also sends scaled-down photos, the words you and your partner wrote, the chapter name either of you chose and who is in the photos; the page says so before “Start Drawing”. Your words are never changed.", tableName: "Settings")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)

            if engine == .cloud {
                Text("When you choose “My AI” for automatic translation, Moments sends your partner’s memories and replies, and the chapter names they chose, to the AI service you set up. It sends only the text, the languages and terms to keep unchanged. Refining one translation may also include how you address each other, nearby replies on the same photo and a general place name, or the chapter's name when no place is known. Photos, GPS coordinates and your people list are never sent.", tableName: "Settings")
                    .font(.footnote)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.ai-translation-privacy")
            }
        }
        .textCase(nil)
    }

    // MARK: - Sections

    private var engineBinding: Binding<AIEngine> {
        Binding(
            get: { engine },
            set: { next in
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    engineRaw = next.rawValue
                }
            }
        )
    }

    private var enginePicker: some View {
        let isAccessibility: Bool = dynamicTypeSize.isAccessibilitySize
        let options: [(engine: AIEngine, label: LocalizedStringKey)] = [
            (.onDevice, "On-device model"),
            (.cloud, "Custom"),
        ]
        return Group {
            if isAccessibility {
                VStack(spacing: 4) {
                    engineSegmentButtons(options: options)
                }
                .padding(4)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
            } else {
                Picker(String(localized: "Model"), selection: engineBinding) {
                    Text("On-device model").tag(AIEngine.onDevice)
                    Text("Custom").tag(AIEngine.cloud)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
        .onChange(of: engineRaw) {
            stopTest()
            stopModelFetch()
            if engine == .onDevice, AppleOnDeviceOrganizer.unavailableReason() == nil {
                AISettings.noteSetupWorks()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.ai-engine")
    }

    @ViewBuilder
    private func engineSegmentButtons(
        options: [(engine: AIEngine, label: LocalizedStringKey)]
    ) -> some View {
        ForEach(options, id: \.engine) { (option: (engine: AIEngine, label: LocalizedStringKey)) in
            let selected: Bool = engine == option.engine
            Button {
                withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                    engineRaw = option.engine.rawValue
                }
            } label: {
                Text(option.label)
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Paper.ink : Paper.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous)
                                .fill(Paper.raised)
                                .shadow(color: Paper.shadow.opacity(0.10), radius: 3, y: 1)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private var onDeviceStatusRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text("Status")
                    .font(.body)
                    .foregroundStyle(Paper.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                onDeviceStatusValue(singleLine: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Status")
                    .font(.body)
                    .foregroundStyle(Paper.ink)
                onDeviceStatusValue(singleLine: false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func onDeviceStatusValue(singleLine: Bool) -> some View {
        if let reason = AppleOnDeviceOrganizer.unavailableReason() {
            Text(reason)
                .font(.subheadline)
                .foregroundStyle(Paper.muted)
                .lineLimit(singleLine ? 1 : nil)
                .multilineTextAlignment(singleLine ? .trailing : .leading)
                .fixedSize(horizontal: singleLine, vertical: !singleLine)
        } else {
            PaperStatus(.done, String(localized: "Ready"))
                .font(.subheadline)
                .fixedSize(horizontal: singleLine, vertical: !singleLine)
        }
    }

    @ViewBuilder
    private var customFieldRows: some View {
        providerRow

        fieldRow("Address") {
            TextField("Address", text: edited($baseURL, as: .address), prompt: Text(verbatim: "https://example.com/v1"))
                .textFieldStyle(.plain)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.body)
                .foregroundStyle(Paper.ink)
                .accessibilityIdentifier("settings.ai-address")
        }

        fieldRow("API key") {
            HStack(spacing: 8) {
                SecureField("API key", text: Binding(
                    get: { apiKey },
                    set: { (typed: String) in
                        guard typed != apiKey else { return }
                        stopModelFetch()
                        pendingSharedPrefixMatch = nil
                        pendingSharedPrefixKey = nil
                        apiKey = typed
                        keyEdited = true
                        markEdited()
                    }
                ))
                .textFieldStyle(.plain)
                // Prevent iOS AutoFill from treating an API key as a login
                // password and showing a "Save Password?" prompt on dismiss.
                .textContentType(.oneTimeCode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.body)
                .foregroundStyle(Paper.ink)
                .onSubmit {
                    storeKey()
                    if canFetchModels, model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        startModelFetch()
                    }
                }
                .accessibilityIdentifier("settings.ai-key")

                PasteButton(payloadType: String.self) { items in
                    handlePastedKey(items)
                }
                .labelStyle(.titleOnly)
                .tint(Paper.accent)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("settings.ai-paste-key")
            }
        }

        if let pendingMatch = pendingSharedPrefixMatch {
            sharedPrefixConfirmRow(pendingMatch)
        }

        modelNameRow

        if reasoningCapability.supported, !reasoningCapability.options.isEmpty {
            reasoningEffortRow(capability: reasoningCapability)
        }
    }

    private var providerRow: some View {
        fieldRow("Provider") {
            VStack(alignment: .leading, spacing: 6) {
                Picker(String(localized: "Provider"), selection: presetBinding) {
                    Text("Custom").tag("")
                    Section("China plans & APIs") {
                        ForEach(AIProviderCatalog.chinaPresets) { preset in
                            Text(verbatim: preset.localizedDisplayTitle).tag(preset.id)
                        }
                    }
                    Section("International APIs") {
                        ForEach(AIProviderCatalog.internationalPresets) { preset in
                            Text(verbatim: preset.localizedDisplayTitle).tag(preset.id)
                        }
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(Paper.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("settings.ai-provider")

                if let preset = selectedPreset {
                    Link(String(localized: "Open API console"), destination: preset.consoleURL)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Paper.accent)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("settings.ai-console")

                    if let notice = preset.termsNotice {
                        Text(verbatim: notice.localizedMessage)
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !preset.supportsVision {
                        Text("Text only. Picking a chapter cover needs a vision-capable model.")
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func sharedPrefixConfirmRow(_ match: AIKeyPrefixMatch) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose which provider this key belongs to before saving or connecting.")
                .font(.caption)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(match.candidates) { candidate in
                Button {
                    confirmSharedPrefixPreset(candidate)
                } label: {
                    Text(verbatim: candidate.localizedDisplayTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Paper.accent)
                        .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("settings.ai-confirm-preset.\(candidate.id)")
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.ai-shared-prefix-confirm")
    }

    private var modelNameRow: some View {
        fieldRow("Model name") {
            VStack(alignment: .leading, spacing: 8) {
                if !fetchedModels.isEmpty, !manualModelEntry {
                    Picker(String(localized: "Model name"), selection: modelPickerBinding) {
                        if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Select a model").tag("")
                        } else if !fetchedModels.contains(where: { $0.id == model }) {
                            Text(verbatim: model).tag(model)
                        }
                        ForEach(fetchedModels) { option in
                            Text(verbatim: option.label).tag(option.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .tint(Paper.accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("settings.ai-model-picker")

                    HStack(spacing: 16) {
                        if modelFetchState == .loading {
                            PaperStatus(.waiting, String(localized: "Fetching models…"))
                                .font(.footnote)
                        } else {
                            Button("Refresh models") { startModelFetch() }
                                .buttonStyle(.borderless)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Paper.accent)
                                .disabled(!canFetchModels)
                                .accessibilityIdentifier("settings.ai-fetch-models")
                        }
                        Button("Enter manually") { manualModelEntry = true }
                            .buttonStyle(.borderless)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Paper.muted)
                            .accessibilityIdentifier("settings.ai-manual-model")
                    }

                    if case .failed(let message) = modelFetchState {
                        Text(verbatim: message)
                            .font(.caption)
                            .foregroundStyle(Paper.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings.ai-model-fetch-error")
                    }
                } else {
                    TextField("Model name", text: edited($model, as: .model), prompt: Text(verbatim: "model-name"))
                        .textFieldStyle(.plain)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body)
                        .foregroundStyle(Paper.ink)
                        .accessibilityIdentifier("settings.ai-model-name")

                    if canFetchModels || modelFetchState != .idle || !fetchedModels.isEmpty {
                        HStack(spacing: 16) {
                            if modelFetchState == .loading {
                                PaperStatus(.waiting, String(localized: "Fetching models…"))
                                    .font(.footnote)
                            } else if canFetchModels {
                                Button("Fetch models") { startModelFetch() }
                                    .buttonStyle(.borderless)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(Paper.accent)
                                    .accessibilityIdentifier("settings.ai-fetch-models")
                            }
                            if !fetchedModels.isEmpty {
                                Button("Choose from list") { manualModelEntry = false }
                                    .buttonStyle(.borderless)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(Paper.accent)
                            }
                        }

                        if case .failed(let message) = modelFetchState {
                            Text(verbatim: message)
                                .font(.caption)
                                .foregroundStyle(Paper.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    private var connectionTestSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PhoneActionButton("Test connection", kind: .prominent, size: .large) {
                testClicked()
            }
            .disabled(status == .testing)
            .opacity(status == .testing ? 0.6 : 1)
            .accessibilityIdentifier("settings.ai-test")

            statusView
        }
    }

    @ViewBuilder
    private var statusView: some View {
        switch status {
        case .idle:
            EmptyView()
        case .incomplete:
            Text("Fill in the address, model name and API key.")
                .font(.footnote)
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("settings.ai-status")
        case .testing:
            PaperStatus(.waiting, String(localized: "Testing…"))
                .font(.footnote)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("settings.ai-status")
        case .connected:
            PaperStatus(.done, String(localized: "Connected."))
                .font(.footnote)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("settings.ai-status")
        case .failed(let failure):
            VStack(alignment: .leading, spacing: 8) {
                PaperStatus(failure.fixesItself ? .waiting : .problem, Self.failureMessage(failure))
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.ai-status")

                let details = Self.failureDetails(failure)
                if !details.isEmpty {
                    Button {
                        showsDetails.toggle()
                    } label: {
                        Label("Details", systemImage: showsDetails ? "chevron.down" : "chevron.forward")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Paper.accent)
                            .padding(.vertical, 8)
                            .frame(minHeight: PhoneMetrics.control)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("settings.ai-details-toggle")

                    if showsDetails {
                        Text(verbatim: details)
                            .font(.caption.monospaced())
                            .foregroundStyle(Paper.muted)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("settings.ai-details")
                    }
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private func fieldRow<Field: View>(_ labelKey: LocalizedStringKey, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(labelKey)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Paper.muted)
            field()
                .frame(minHeight: PhoneMetrics.control, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    private func reasoningEffortRow(capability: AIReasoningCapability) -> some View {
        fieldRow("Reasoning effort") {
            Picker(
                String(localized: "Reasoning effort"),
                selection: reasoningEffortBinding(for: capability)
            ) {
                ForEach(capability.options, id: \.self) { effort in
                    Text(AISettings.reasoningEffortLabel(for: effort, capability: capability))
                        .tag(effort)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .tint(Paper.accent)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("settings.ai.reasoning-effort")
        }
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
                markEdited()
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

    // MARK: - Keychain & Item 25 Guard

    private func loadFromKeychain() {
        AISettings.tieKeptKey()
        AISettings.syncWithKeychain()
        if case .found(let key) = AIKeychain.lookup(for: .openAICompatible) {
            keptKey = key
        } else {
            keptKey = nil
        }
        let current = AISettings.load()
        keptHost = current.keyHost
        pendingSharedPrefixMatch = nil
        pendingSharedPrefixKey = nil
        apiKey = AIKeyGuard.keyShown(kept: keptKey, keyHost: keptHost, address: current.baseURL)
        keyEdited = false
        if let resolved = current.resolvedPreset {
            if presetID != resolved.id { presetID = resolved.id }
            if providerID != resolved.providerID { providerID = resolved.providerID }
        }
    }

    private func edited(_ binding: Binding<String>, as field: AIKeyGuard.Field) -> Binding<String> {
        Binding(
            get: { binding.wrappedValue },
            set: { (typed: String) in
                guard typed != binding.wrappedValue else { return }
                // Item 25: changing to another host empties the key box so the
                // saved key can never go to a different domain.
                if field == .address {
                    let hadPendingSharedPrefix = pendingSharedPrefixMatch != nil
                    resetFetchedModels()
                    pendingSharedPrefixMatch = nil
                    pendingSharedPrefixKey = nil
                    if AIKeyGuard.changesHost(from: binding.wrappedValue, to: typed) || hadPendingSharedPrefix {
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
                markEdited()
            }
        )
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
                        markEdited()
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
                    markEdited()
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
                markEdited()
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
                markEdited()
            }
            apiKey = raw
            keyEdited = true
            markEdited()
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
            markEdited()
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
            markEdited()
        }
        apiKey = confirmedKey
        keyEdited = true
        markEdited()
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
                      engine == .cloud,
                      !awaitingSharedPrefixConfirmation,
                      baseURL.trimmingCharacters(in: .whitespacesAndNewlines) == targetBaseURL,
                      apiKey.trimmingCharacters(in: .whitespacesAndNewlines) == targetKey else { return }
                fetchedModels = models
                modelFetchState = .idle
                if !models.isEmpty {
                    manualModelEntry = false
                    if let first = AISettings.modelToFillIn(from: models, model: model, address: baseURL) {
                        model = first
                        markEdited()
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
                      engine == .cloud,
                      !awaitingSharedPrefixConfirmation,
                      baseURL.trimmingCharacters(in: .whitespacesAndNewlines) == targetBaseURL,
                      apiKey.trimmingCharacters(in: .whitespacesAndNewlines) == targetKey else { return }
                let failure = (try? AIFailure.reading(error)) ?? AIFailure(.other)
                let message: String
                switch failure.kind {
                case .badKey, .addressNotFound, .regionNotServed, .offline, .insecureAddress:
                    message = Self.failureMessage(failure)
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

    private func markEdited() {
        throttleHeard = false
        stopTest()
        AISettings.store.set(CloudProvider.openAICompatible.rawValue, forKey: AISettings.providerKey)
    }

    private func storeKey() {
        guard keyEdited, !awaitingSharedPrefixConfirmation else { return }
        if apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           AIKeyGuard.keyShown(kept: keptKey, keyHost: keptHost, address: baseURL).isEmpty {
            keyEdited = false
            return
        }
        if AISettings.keepKey(
            apiKey,
            forAddress: baseURL,
            model: model,
            reasoningEffort: reasoningEffortRaw,
            providerID: providerID,
            presetID: presetID
        ) {
            let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            keptKey = trimmed.isEmpty ? nil : trimmed
            keptHost = AISettings.load().keyHost
        }
        keyEdited = false
        tellTheThrottle()
        NotificationCenter.default.post(name: .aiKeySaved, object: nil)
    }

    private func commitEdits() {
        storeKey()
        AISettings.syncMetadataToKeychain(
            address: baseURL,
            model: model,
            reasoningEffort: reasoningEffortRaw,
            providerID: providerID,
            presetID: presetID
        )
        if !throttleHeard { tellTheThrottle() }
        onCommit?()
    }

    private func commitAndDismiss() {
        commitEdits()
        // Clear the SecureField before dismissing so iOS AutoFill does not
        // mistake an API key for a login password and show "Save Password?".
        apiKey = ""
        keyEdited = false
        dismiss()
    }

    private func tellTheThrottle() {
        throttleHeard = true
        let setUp = customSetUp()
        Task { await AIThrottle.shared.forget(setUp: setUp) }
    }

    private func customSetUp() -> AIEndpoint? {
        var settings = AISettings.load()
        settings.provider = .openAICompatible
        return try? NoteOrganizerFactory.cloudEndpoint(settings: settings).get()
    }

    // MARK: - Connection Test

    private var setupFilledIn: Bool {
        AISettings.isFilledIn(address: baseURL, model: model, key: apiKey) && Self.looksLikeAddress(baseURL)
    }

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
        testRun?.cancel()
        throttleHeard = true
        showsDetails = false
        status = .testing
        testRun = Task { await runTest() }
    }

    private func stopTest() {
        guard let run = testRun else { return }
        run.cancel()
        testRun = nil
        status = .idle
    }

    private func runTest() async {
        var settings = AISettings.load()
        settings.provider = .openAICompatible
        var organizer = NoteOrganizerFactory.cloudOrganizer(settings: settings, apiKey: AIKeychain.key(for:))
        organizer.wait = AIConnection.testingWait
        organizer.send = { request in try await AIConnection.testing.data(for: request) }
        let tested: AIEndpoint? = try? organizer.endpoint.get()
        await AIThrottle.shared.forget(setUp: tested)
        guard !Task.isCancelled else { return }
        let sample = NoteOrganizerContext(noteText: String(localized: "The café by the river was quiet in the afternoon."))
        do {
            _ = try await organizer.organize(sample)
            guard !Task.isCancelled else { return }
            status = .connected
            if customSetUp() == tested { AISettings.noteSetupWorks() }
        } catch {
            guard !Task.isCancelled else { return }
            let failure: AIFailure
            do {
                failure = try AIFailure.reading(error)
            } catch {
                failure = AIFailure(.other)
            }
            MomentsLog.aiConnectionTestFailed(failure)
            status = .failed(failure)
        }
    }

    static func looksLikeAddress(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return false }
        return host.contains(".") || host == "localhost"
    }

    static func failureMessage(_ failure: AIFailure) -> String {
        switch failure.kind {
        case .notSetUp:
            return String(localized: "Fill in the address, model name and API key.")
        case .unavailable:
            return failure.detail.isEmpty ? String(localized: "The model couldn't answer. What it said is under Details.") : failure.detail
        case .badKey:
            return String(localized: "The API key is wrong or no longer valid. Copy it again from the service's website.")
        case .noBalance:
            return String(localized: "This account is out of credit. Moments carries on by itself after you top it up.")
        case .quotaUsedUp:
            return String(localized: "This account's quota is used up. Moments carries on by itself after you top it up or use another key.")
        case .periodQuotaExhausted:
            return String(localized: "This plan's quota for the current window is used up. Wait for it to reset, and Moments will try again later.")
        case .regionNotServed:
            return String(localized: "The service doesn't accept requests from this network (a regional limit). Turn on a proxy or use another service.")
        case .forbidden:
            return String(localized: "This key isn't allowed to use this model. Check the key's permissions on the service's website.")
        case .modelNotFound:
            let name = failure.model ?? ""
            return String(localized: "This service has no model called “\(name)”. Check the model name.")
        case .addressNotFound:
            return String(localized: "There's no AI service at this address. Check the address.")
        case .badRequest:
            return String(localized: "The service didn't accept the request. Check the address and the model name.")
        case .badAnswer:
            return String(localized: "The model answered, but not in the form needed. Try another model.")
        case .refused:
            return String(localized: "The model declined to answer.")
        case .insecureAddress:
            return String(localized: "needs an https:// address")
        case .cannotConnect:
            return String(localized: "Can't reach this address. Check the address and the network.")
        case .offline:
            return String(localized: "No connection")
        case .timedOut:
            return String(localized: "The service took too long to answer. Moments tries again later.")
        case .rateLimited:
            return String(localized: "Too many requests too quickly. Moments tries again later.")
        case .serverError:
            return String(localized: "Something went wrong at the service's end. Moments tries again later.")
        case .overloaded:
            return String(localized: "The service is too busy right now. Moments tries again later.")
        case .other:
            return String(localized: "The model couldn't answer. What it said is under Details.")
        }
    }

    static func failureDetails(_ failure: AIFailure) -> String {
        var parts: [String] = []
        if let status = failure.status, !failure.detail.hasPrefix("HTTP \(status)") {
            parts.append("HTTP \(status)")
        }
        if let networkCode = failure.networkCode {
            parts.append("NSURLErrorDomain \(networkCode)")
        }
        if !failure.detail.isEmpty {
            parts.append(failure.detail)
        }
        return parts.joined(separator: " · ")
    }
}
