import MomentsCore
import SwiftUI

/// Menu visibility policy for chapter actions on iPhone (PS-6 / Q3):
/// a partner viewing a received shared chapter sees only "Rename for me…",
/// never real "Rename" or cover controls; the owner never sees "Rename for me…".
enum PhoneChapterMenuPolicy {
    struct Availability: Equatable, Sendable {
        let showsRenameForMe: Bool
        let showsRename: Bool
        let showsCoverControls: Bool
    }

    static func availability(canSetPrivateAlias: Bool) -> Availability {
        canSetPrivateAlias
            ? Availability(showsRenameForMe: true, showsRename: false, showsCoverControls: false)
            : Availability(showsRenameForMe: false, showsRename: true, showsCoverControls: true)
    }
}

/// Resolves the share owner's display name for the grey line under a partner's
/// private chapter name, returning `nil` when unnamed so the resolver falls
/// back to `"Shared chapter name: %@"`.
enum PhoneChapterAliasOwnerName {
    static func resolve(partnerName: String, people: [PhonePeople.Entry]?) -> String? {
        let typed = partnerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        let person = people?.first(where: { $0.relation?.role == .partner })?.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (person?.isEmpty == false) ? person : nil
    }
}

/// Identifies a received shared chapter whose partner-only private name is being edited.
struct PhoneChapterAliasTarget: Identifiable, Equatable {
    let id: String
    let currentDisplayName: String
    let realName: String
    let hasAlias: Bool
}

/// Native iOS 26 sheet for a partner's private chapter name ("Rename for me…",
/// PS-6 Scene 7C): prefilled with the current display name, shows the owner's
/// real-name grey line, and offers "Restore original name" when an alias exists.
struct PhoneChapterAliasSheet: View {
    let target: PhoneChapterAliasTarget
    let ownerDisplayName: String?
    let onSave: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @FocusState private var isFieldFocused: Bool

    init(target: PhoneChapterAliasTarget, ownerDisplayName: String?, onSave: @escaping (String?) -> Void) {
        self.target = target
        self.ownerDisplayName = ownerDisplayName
        self.onSave = onSave
        _draft = State(initialValue: target.currentDisplayName)
    }

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool {
        !trimmedDraft.isEmpty && trimmedDraft != target.currentDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        let greyLine = ChapterDisplayTitleResolver.localizedOwnerGreyLine(real: target.realName, ownerDisplayName: ownerDisplayName)

        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Name only you see", tableName: "MainWindow")
                            .font(.footnote.weight(.medium)).foregroundStyle(Paper.muted).padding(.horizontal, 4)

                        HStack(spacing: 8) {
                            TextField(String(localized: "Name only you see", table: "MainWindow"), text: $draft)
                                .font(.body).foregroundStyle(Paper.ink).focused($isFieldFocused)
                                .submitLabel(.done).onSubmit { saveAndDismiss() }
                                .accessibilityIdentifier("chapter.alias.field")
                            if !draft.isEmpty {
                                Button { draft = "" } label: {
                                    Image(systemName: "xmark.circle.fill").font(.body).foregroundStyle(Paper.muted)
                                        .frame(minWidth: PhoneMetrics.control, minHeight: PhoneMetrics.control)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).accessibilityLabel(String(localized: "Clear"))
                                .accessibilityIdentifier("chapter.alias.clear")
                            }
                        }
                        .padding(.leading, 14).padding(.trailing, draft.isEmpty ? 14 : 4)
                        .frame(minHeight: PhoneMetrics.control).background(Paper.well, in: shape)

                        if let greyLine {
                            Text(verbatim: greyLine).font(.caption).foregroundStyle(Paper.muted).padding(.horizontal, 4)
                                .accessibilityIdentifier("chapter.alias.greyLine")
                        }
                        Text(String(localized: "Only you see this name. The chapter’s real name stays “\(target.realName)”.", table: "MainWindow"))
                            .font(.footnote).foregroundStyle(Paper.muted).padding(.horizontal, 4)
                            .accessibilityIdentifier("chapter.alias.helper")
                    }

                    if target.hasAlias {
                        Button { onSave(nil); dismiss() } label: {
                            Text("Restore original name", tableName: "MainWindow").font(.body.weight(.medium)).foregroundStyle(Paper.accent)
                                .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).phoneGroup().accessibilityIdentifier("chapter.alias.restore")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Label { Text("Stored in your own private iCloud zone", tableName: "MainWindow") } icon: {
                            Image(systemName: "lock").foregroundStyle(Paper.partner)
                        }
                        .font(.footnote.weight(.medium)).foregroundStyle(Paper.ink)
                        Text("Syncs to your own devices. Never changes the real name or sends to your partner.", tableName: "MainWindow")
                            .font(.caption).foregroundStyle(Paper.muted)
                    }
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading).background(Paper.well, in: shape)
                }
            }
            .navigationTitle(Text("Rename for me", tableName: "MainWindow"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { dismiss() }.accessibilityIdentifier("chapter.alias.close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { saveAndDismiss() }.fontWeight(.semibold).disabled(!canSave)
                        .accessibilityIdentifier("chapter.alias.save")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chapter.alias.sheet")
        .onAppear { isFieldFocused = true }
    }

    private func saveAndDismiss() {
        guard canSave else { return }
        onSave(trimmedDraft)
        dismiss()
    }
}
