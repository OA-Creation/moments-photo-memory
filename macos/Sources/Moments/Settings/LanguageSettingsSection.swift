import SwiftUI

/// Presentation logic for the Mac in-app Language picker (Item 111 · 3A).
enum LanguageSettingsPresentation {
    /// True when the newly chosen language differs from the language Moments
    /// launched with, so menus and windows need a one-click relaunch.
    static func needsRelaunch(selected: AppLanguage, atLaunch: AppLanguage) -> Bool {
        selected != atLaunch
    }
}

/// Settings › General's Language section: native picker listing system default
/// plus every supported language in its own autonym, paired with a compact
/// pending-relaunch banner when the selection differs from `AppLanguage.atLaunch`.
struct LanguageSettingsSection: View {
    let launchLanguage: AppLanguage
    let loadLanguage: () -> AppLanguage
    let saveLanguage: (AppLanguage) -> Void
    let relaunch: @MainActor () -> Void

    @State private var selectedLanguage: AppLanguage
    @State private var translationSettings: TranslationSettingsModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor
    init(
        launchLanguage: AppLanguage = AppLanguage.atLaunch,
        loadLanguage: @escaping () -> AppLanguage = { AppLanguage.chosen() },
        saveLanguage: @escaping (AppLanguage) -> Void = { AppLanguage.choose($0) },
        relaunch: @escaping @MainActor () -> Void = { AppLanguage.relaunch() },
        translationDefaults: UserDefaults = TranslationSettings.store,
        cloudAIConfiguredProvider: @escaping () -> Bool = { TranslationSettings.isCloudAIConfigured() }
    ) {
        self.launchLanguage = launchLanguage
        self.loadLanguage = loadLanguage
        self.saveLanguage = saveLanguage
        self.relaunch = relaunch
        self._selectedLanguage = State(initialValue: loadLanguage())
        self._translationSettings = State(
            initialValue: TranslationSettingsModel(
                defaults: translationDefaults,
                cloudAIConfiguredProvider: cloudAIConfiguredProvider
            )
        )
    }

    private var needsRelaunch: Bool {
        LanguageSettingsPresentation.needsRelaunch(selected: selectedLanguage, atLaunch: launchLanguage)
    }

    var body: some View {
        Section {
            Picker(
                String(localized: "Language"),
                selection: Binding(
                    get: { selectedLanguage },
                    set: { next in
                        guard next != selectedLanguage else { return }
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                            selectedLanguage = next
                        }
                        saveLanguage(next)
                    }
                )
            ) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.nativeName).tag(language)
                }
            }
            .accessibilityIdentifier("settings.language.picker")
            .id(SettingsJump.language)
            .onAppear {
                selectedLanguage = loadLanguage()
                translationSettings.reload()
            }

            if needsRelaunch {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .foregroundStyle(Paper.accent)
                        .accessibilityHidden(true)
                    Text(String(localized: "Restart Moments to switch menus and windows to the new language."))
                        .font(.callout)
                        .foregroundStyle(Paper.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.language.relaunch-note")
                    Spacer(minLength: 8)
                    Button(String(localized: "Restart Now")) {
                        relaunch()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityIdentifier("settings.language.relaunch")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    Paper.accent.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
                )
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.language.relaunch-banner")
            }

            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $translationSettings.isAutoTranslateEnabled) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Translate into my language", tableName: "Translation")
                            .foregroundStyle(Paper.ink)
                        Text(
                            "Automatically translates memories and replies your partner writes in another language. What you write stays as written.",
                            tableName: "Translation"
                        )
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .accessibilityIdentifier("settings.language.autoTranslate")

                if translationSettings.isAutoTranslateEnabled {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Default translation", tableName: "Translation")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Paper.muted)

                        engineOptionRow(
                            engine: .apple,
                            title: String(localized: "Apple offline translation (Default)", table: "Translation"),
                            isEnabled: true,
                            identifier: "settings.language.engine.apple"
                        )

                        engineOptionRow(
                            engine: .cloudAI,
                            title: String(localized: "My AI", table: "Translation"),
                            isEnabled: translationSettings.isCloudAIConfigured,
                            identifier: "settings.language.engine.cloudAI"
                        )

                        if !translationSettings.isCloudAIConfigured {
                            let aiTabTitle = SettingsTab.aiFilms.title
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(
                                    String(
                                        localized: "Set up a cloud model in \(aiTabTitle) to use My AI.",
                                        table: "Translation"
                                    )
                                )
                                    .font(.caption)
                                    .foregroundStyle(Paper.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button {
                                    SettingsJump.request(SettingsJump.ai)
                                } label: {
                                    Text("Set up AI", tableName: "Translation")
                                        .font(.caption)
                                        .foregroundStyle(Paper.accent)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings.language.engine.setupAI")
                            }
                            .padding(.leading, 20)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("settings.language.engine.aiHint")
                        }
                    }

                    if translationSettings.effectiveDefaultEngine == .cloudAI {
                        PaperStatus(
                            .done,
                            String(
                                localized: "Uses your configured AI service automatically for your partner's memories, replies and chapter names.",
                                table: "Translation"
                            )
                        )
                        .font(.caption)
                        .accessibilityIdentifier("settings.language.autoTranslateStatus")
                    } else {
                        PaperStatus(
                            .done,
                            String(
                                localized: "Uses Apple offline translation by default. Right-click any item to refine with your AI.",
                                table: "Translation"
                            )
                        )
                        .font(.caption)
                        .accessibilityIdentifier("settings.language.autoTranslateStatus")
                    }
                } else {
                    Text(
                        "Automatic translation is off. Memories and replies stay in their original language (you can still right-click to translate with AI).",
                        tableName: "Translation"
                    )
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.language.autoTranslateStatus")
                }
            }
        }
    }

    private func engineOptionRow(
        engine: TranslationDefaultEngine,
        title: String,
        isEnabled: Bool,
        identifier: String
    ) -> some View {
        let isSelected = translationSettings.effectiveDefaultEngine == engine
        return TranslationEngineOptionRow(
            title: title,
            isSelected: isSelected,
            isEnabled: isEnabled,
            identifier: identifier
        ) {
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                translationSettings.defaultEngine = engine
            }
        }
    }
}

private struct TranslationEngineOptionRow: View {
    let title: String
    let isSelected: Bool
    let isEnabled: Bool
    let identifier: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button {
            guard isEnabled else { return }
            action()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.callout)
                    .foregroundStyle(isSelected ? Paper.accent : Paper.muted)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.callout)
                    .foregroundStyle(isEnabled ? Paper.ink : Paper.muted)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                isHovering && isEnabled ? Paper.wellHover : Color.clear,
                in: RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}
