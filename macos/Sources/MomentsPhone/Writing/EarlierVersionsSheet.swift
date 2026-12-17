import MomentsCore
import SwiftUI

/// Pure translation rules for `EarlierVersionsSheet` (`T4-iOS/notes.md` Q3-A):
/// partner historical versions translate automatically with quiet footnotes,
/// while this person's own versions always stay verbatim in their original language.
enum EarlierVersionsTranslationRule {
    static func shouldTranslate(isOwn: Bool) -> Bool {
        !isOwn
    }

    static func currentItemID(memoryID: String) -> String {
        "earlier.current.\(memoryID)"
    }

    static func revisionItemID(versionID: String) -> String {
        "earlier.revision.\(versionID)"
    }
}

/// Read-only sheet listing the current version of a memory followed by its
/// earlier versions, newest first (mock-up C10). Touch and hold selects text
/// to copy; nothing here edits or deletes stored history.
struct EarlierVersionsSheet: View {
    let history: WritingMemoryVersionHistory
    var glossary: TranslationGlossary = .empty
    var coarsePlaceName: String? = nil
    var onOpenAISettings: (@MainActor () -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 12) {
                    versionCard(
                        itemID: EarlierVersionsTranslationRule.currentItemID(memoryID: history.memoryID),
                        label: String(localized: "Now · \(Self.formatTimestamp(history.currentUpdatedAt))"),
                        text: history.currentText,
                        identifier: "writing.earlierVersions.current"
                    )

                    ForEach(history.earlier) { (version: WritingEarlierVersion) in
                        versionCard(
                            itemID: EarlierVersionsTranslationRule.revisionItemID(versionID: version.id),
                            label: Self.earlierLabel(for: version),
                            text: version.text,
                            identifier: "writing.earlierVersions.item.\(version.id)"
                        )
                    }

                    Text("The same memory was changed on two devices at once, and the newer one was kept. The other one is saved here and won’t be lost. Touch and hold to copy.")
                        .font(.footnote)
                        .foregroundStyle(Paper.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .padding(.top, 4)
                        .accessibilityIdentifier("writing.earlierVersions.note")
                }
            }
            .navigationTitle(sheetTitle)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) {
                        dismiss()
                    }
                    .accessibilityIdentifier("writing.earlierVersions.close")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("writing.earlierVersions.sheet")
        }
        .presentationDetents([.medium, .large])
    }

    private var sheetTitle: String {
        if history.isOwn {
            return String(localized: "My memory · Earlier versions")
        }
        return String(localized: "\(history.authorName)’s memory · Earlier versions")
    }

    private func versionCard(
        itemID: String,
        label: String,
        text: String,
        identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
            if EarlierVersionsTranslationRule.shouldTranslate(isOwn: history.isOwn) {
                TranslatedTextBlock(
                    itemID: itemID,
                    text: text,
                    author: .partner,
                    glossary: glossary,
                    presentation: .expanded,
                    font: PaperType.memory,
                    foregroundStyle: Paper.ink,
                    textSelectionEnabled: true,
                    translationContext: {
                        TranslationContext(
                            authorRoleDescription: "partner earlier memory version",
                            coarsePlaceName: coarsePlaceName
                        )
                    },
                    onOpenAISettings: onOpenAISettings,
                    accessibilityIDPrefix: identifier,
                    aiNotConfiguredMessage: PhoneTranslationGuidance.aiNotConfiguredMessage,
                    aiNotConfiguredActionTitle: PhoneTranslationGuidance.aiNotConfiguredActionTitle
                )
            } else {
                Text(text)
                    .font(PaperType.memory)
                    .foregroundStyle(Paper.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .phoneGroup()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    private static func earlierLabel(for version: WritingEarlierVersion) -> String {
        let date: String = formatTimestamp(version.editedAt)
        if version.isConflict {
            return String(localized: "\(date) · Version from another device")
        }
        return date
    }

    private static func formatTimestamp(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}
