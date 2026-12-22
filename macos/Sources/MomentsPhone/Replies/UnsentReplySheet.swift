import MomentsCore
import SwiftUI
import UIKit

/// A line written on a notification that was not sent (approved mock-up A8):
/// why, the words, and what to do with them.
struct UnsentReplySheet: View {
    let reply: NotificationReply
    let onLetGo: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 14) {
                    Text(verbatim: Self.reason(for: reply))
                        .font(.footnote)
                        .foregroundStyle(Paper.muted)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("unsentReply.reason")
                    Text(verbatim: reply.text)
                        .font(PaperType.comment)
                        .foregroundStyle(Paper.ink)
                        .textSelection(.enabled)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
                        .accessibilityIdentifier("unsentReply.words")
                    PhoneGlassButton(
                        String(localized: "Copy These Words", table: "Recent"),
                        symbol: "doc.on.doc", glass: .prominent, fillsWidth: true
                    ) {
                        UIPasteboard.general.string = reply.text
                        onLetGo()
                    }
                    .controlSize(.large)
                    .accessibilityIdentifier("unsentReply.copy")
                    Button(action: onLetGo) {
                        // "Discard" in Recent is the answer about unsaved edits.
                        Text("Discard", tableName: "MainWindow")
                            .font(.subheadline)
                            .foregroundStyle(Paper.muted)
                            .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("unsentReply.discard")
                }
            }
            .navigationTitle(Text("Your words are still here", tableName: "Recent"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                        .accessibilityIdentifier("unsentReply.close")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    static func reason(for reply: NotificationReply) -> String {
        guard reply.state != .undeliverable(.notSaved) else {
            return String(localized: "Moments couldn’t save this, so it wasn’t sent.", table: "Recent")
        }
        return String(localized: "What you were answering is no longer there, so this wasn’t sent.", table: "Recent")
    }
}
