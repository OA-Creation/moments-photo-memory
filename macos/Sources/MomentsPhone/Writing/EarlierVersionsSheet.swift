import MomentsCore
import SwiftUI

/// Read-only sheet listing the current version of a memory followed by its
/// earlier versions, newest first (mock-up C10). Touch and hold selects text
/// to copy; nothing here edits or deletes stored history.
struct EarlierVersionsSheet: View {
    let history: WritingMemoryVersionHistory

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PhoneSheet(sheetTitle) {
            VStack(alignment: .leading, spacing: 12) {
                versionCard(
                    label: String(localized: "Now · \(Self.formatTimestamp(history.currentUpdatedAt))"),
                    text: history.currentText,
                    identifier: "writing.earlierVersions.current"
                )

                ForEach(history.earlier) { (version: WritingEarlierVersion) in
                    versionCard(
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
        } leading: {
            PhoneGlassButton("Close", symbol: "xmark", glass: .regular, iconOnly: true) {
                dismiss()
            }
            .accessibilityIdentifier("writing.earlierVersions.close")
        } trailing: {
            EmptyView()
        }
        .presentationDetents([.medium, .large])
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("writing.earlierVersions.sheet")
    }

    private var sheetTitle: String {
        if history.isOwn {
            return String(localized: "My memory · Earlier versions")
        }
        return String(localized: "\(history.authorName)’s memory · Earlier versions")
    }

    private func versionCard(label: String, text: String, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Paper.muted)
                .fixedSize(horizontal: false, vertical: true)
            Text(text)
                .font(PaperType.memory)
                .foregroundStyle(Paper.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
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
