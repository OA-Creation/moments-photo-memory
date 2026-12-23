// high-risk: sharing: the only page that shows words that were not sent, and the button that lets them go
import AppKit
import MomentsCore
import SwiftUI

/// A line written on a Mac notification that was not sent: why, the words,
/// and what to do with them. The iPhone's `UnsentReplySheet` in the Mac's
/// sheet.
struct MacUnsentReplySheet: View {
    let reply: NotificationReply
    let onLetGo: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PaperSheet(
            String(localized: "Your words are still here", table: "Recent"),
            subtitle: UnsentReplyNotice.reason(for: reply)
        ) {
            ScrollView {
                Text(verbatim: reply.text)
                    .font(PaperType.comment)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .accessibilityIdentifier("unsentReply.words")
            }
            .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
        } footer: {
            Button(String(localized: "Discard", table: "MainWindow"), action: onLetGo)
                .accessibilityIdentifier("unsentReply.discard")
            Spacer()
            Button(String(localized: "Close")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("unsentReply.close")
            Button(String(localized: "Copy These Words", table: "Recent")) {
                NSPasteboard.general.clearContents()
                // Only words that are really on the clipboard may go.
                if NSPasteboard.general.setString(reply.text, forType: .string) { onLetGo() }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("unsentReply.copy")
        }
        .frame(width: 480, height: 300)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("unsentReply.sheet")
    }
}

private struct MacUnsentReplyPresentation: ViewModifier {
    let replies: UnsentReplies

    func body(content: Content) -> some View {
        // Read here, so that the sheet follows what is on show.
        let shown: NotificationReply? = replies.shown
        let item: Binding<NotificationReply?> = Binding(
            get: { shown == nil ? nil : replies.shown },
            set: { (new: NotificationReply?) in
                if new == nil, replies.shown != nil { replies.close() }
            }
        )
        content
            .sheet(item: item, onDismiss: { replies.offer() }) { (reply: NotificationReply) in
                MacUnsentReplySheet(reply: reply) { replies.letGo(reply) }
            }
            // Opening the window again is the Mac's next visit.
            .onAppear {
                #if DEBUG
                replies.offerUITestSample()
                #endif
                replies.cameBackLater()
                replies.offer()
            }
    }
}

extension View {
    /// Shows what was written on a notification and will not be sent.
    func macUnsentReplySheet(_ replies: UnsentReplies) -> some View {
        modifier(MacUnsentReplyPresentation(replies: replies))
    }
}

#if DEBUG
/// UI tests leave the notification center alone.
private struct NoUnsentNotices: UnsentReplyNotices {
    func post(_ carrying: NotificationReply?) async {}
    func withdraw(carrying id: String) {}
    func withdrawPlain() {}
    func carried() async -> [NotificationReply] { [] }
}

private extension UnsentReplies {
    /// `-MomentsUITestUnsentReply targetGone` (or `notSaved`).
    func offerUITestSample() {
        guard TestDataIsolationGuard.isTestProcess,
              let reason = UserDefaults.standard.string(forKey: "MomentsUITestUnsentReply").flatMap(NotificationReply.Reason.init),
              let reply = NotificationReplyInbox.reply(
                "下次一定带", for: .memory(id: "gone"), notification: "sample", library: nil, id: "unsent-sample"
              ) else { return }
        notices = NoUnsentNotices()
        hold(NotificationReplyInbox(folder: .temporaryDirectory.appending(path: "UnsentSample")).giveUp(reply, reason).reply)
    }
}
#endif
