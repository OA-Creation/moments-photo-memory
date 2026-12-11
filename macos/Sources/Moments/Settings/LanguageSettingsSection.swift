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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor
    init(
        launchLanguage: AppLanguage = AppLanguage.atLaunch,
        loadLanguage: @escaping () -> AppLanguage = { AppLanguage.chosen() },
        saveLanguage: @escaping (AppLanguage) -> Void = { AppLanguage.choose($0) },
        relaunch: @escaping @MainActor () -> Void = { AppLanguage.relaunch() }
    ) {
        self.launchLanguage = launchLanguage
        self.loadLanguage = loadLanguage
        self.saveLanguage = saveLanguage
        self.relaunch = relaunch
        self._selectedLanguage = State(initialValue: loadLanguage())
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
                .transition(.opacity.combined(with: .move(edge: .top)))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.language.relaunch-banner")
            }
        }
    }
}
