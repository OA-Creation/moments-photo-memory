import Foundation
import MomentsCore
import SwiftUI

/// Warm-paper sheet for viewing and managing small daily groups on Mac.
struct MacDailyCirclesSheet: View {
    let circles: [MacDailyCircleSummary]

    @Environment(\.dismiss) private var dismiss
    @Environment(SharingController.self) private var sharing: SharingController?
    @State private var busyCircleID: String?
    @State private var errorMessage: String?
    @State private var pendingAction: PendingAction?

    enum PendingAction: Identifiable, Equatable {
        case leave(MacDailyCircleSummary)
        case dissolve(MacDailyCircleSummary)
        case removeMember(circle: MacDailyCircleSummary, member: MacDailyCircleMember)

        var id: String {
            switch self {
            case .leave(let c): return "leave.\(c.id)"
            case .dissolve(let c): return "dissolve.\(c.id)"
            case .removeMember(let c, let m): return "remove.\(c.id).\(m.accountID)"
            }
        }

        var circleID: String {
            switch self {
            case .leave(let c), .dissolve(let c), .removeMember(let c, _): return c.id
            }
        }

        var title: String {
            switch self {
            case .leave(let c): return String(localized: "Leave “\(c.name)”?", table: "Recent")
            case .dissolve(let c): return String(localized: "Dissolve “\(c.name)”?", table: "Recent")
            case .removeMember(_, let m): return String(localized: "Remove “\(m.displayName)”?", table: "Recent")
            }
        }

        var message: String {
            switch self {
            case .leave: return String(localized: "Its daily photos will be removed from this Mac. Anything you already kept in a chapter stays.", table: "Recent")
            case .dissolve: return String(localized: "This removes the small group for everyone. Anything already kept in a chapter stays.", table: "Recent")
            case .removeMember: return String(localized: "They will no longer see new photos in this small group. Anything already kept in a chapter stays.", table: "Recent")
            }
        }

        var destructiveButtonTitle: String {
            switch self {
            case .leave: return String(localized: "Leave Group", table: "Recent")
            case .dissolve: return String(localized: "Dissolve Group", table: "Recent")
            case .removeMember: return String(localized: "Remove Member", table: "Recent")
            }
        }
    }

    var body: some View {
        PaperSheet(
            String(localized: "Small groups", table: "Recent"),
            subtitle: String(localized: "Stays in Daily until you add it to a chapter.", table: "Recent")
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let errorMessage {
                        PaperStatus(.problem, errorMessage).font(.callout).accessibilityIdentifier("daily.groups.error")
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "heart.fill").foregroundStyle(Paper.accent).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Just us", tableName: "Recent").font(.callout.weight(.medium)).foregroundStyle(Paper.ink)
                            Text("Shared with your partner", tableName: "Recent").font(.caption).foregroundStyle(Paper.muted)
                        }
                        Spacer(minLength: 8)
                    }
                    .paperWell(padding: 12).accessibilityIdentifier("daily.groups.justUs")

                    if circles.isEmpty {
                        Text(Self.emptyText(offersNewCircle: NewCircleFlag.isEnabled))
                            .font(.callout).foregroundStyle(Paper.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .paperWell(padding: 14).accessibilityIdentifier("daily.groups.empty")
                    } else {
                        ForEach(circles, content: circleCard)
                    }
                }
            }
        } footer: {
            Button(String(localized: "Done")) { dismiss() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("daily.groups.done")
        }
        .frame(width: 440, height: 380)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("daily.groups.sheet")
        .confirmationDialog(
            pendingAction?.title ?? "",
            isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }),
            titleVisibility: .visible
        ) {
            if let pendingAction {
                switch pendingAction {
                case .leave(let c):
                    Button(pendingAction.destructiveButtonTitle, role: .destructive) { runGroupAction(circleID: c.id) { try await $0.leaveCircle(circleID: c.id) } }
                case .dissolve(let c):
                    Button(pendingAction.destructiveButtonTitle, role: .destructive) { runGroupAction(circleID: c.id) { try await $0.dissolveCircle(circleID: c.id) } }
                case .removeMember(let c, let m):
                    Button(pendingAction.destructiveButtonTitle, role: .destructive) { runGroupAction(circleID: c.id) { try await $0.removeCircleMember(accountID: m.accountID, fromCircleID: c.id) } }
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) { pendingAction = nil }
        } message: {
            Text(pendingAction?.message ?? "")
        }
    }

    /// Groups are made on the iPhone, so this promises nothing while it offers no new ones.
    static func emptyText(offersNewCircle: Bool) -> String {
        offersNewCircle
            ? String(localized: "Small groups you create or join on iPhone appear here.", table: "Recent")
            : String(localized: "No circles yet", table: "Recent")
    }

    private func circleCard(_ circle: MacDailyCircleSummary) -> some View {
        let isBusy = busyCircleID == circle.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(circle.name).font(.callout.weight(.semibold)).foregroundStyle(Paper.ink)
                    Text(circle.isOwner ? String(localized: "Created by you", table: "Recent") : String(localized: "Joined", table: "Recent"))
                        .font(.caption).foregroundStyle(Paper.muted)
                }
                Spacer(minLength: 8)
                if isBusy {
                    WaitingLine(text: String(localized: "Loading"))
                } else if circle.isOwner {
                    Button(String(localized: "Dissolve group…", table: "Recent")) { pendingAction = .dissolve(circle) }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(Paper.accent)
                        .accessibilityIdentifier("daily.groups.dissolve.\(circle.id)")
                } else {
                    Button(String(localized: "Leave group…", table: "Recent")) { pendingAction = .leave(circle) }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(Paper.accent)
                        .accessibilityIdentifier("daily.groups.leave.\(circle.id)")
                }
            }
            if !circle.members.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(circle.members) { member in
                        HStack(spacing: 8) {
                            Text(member.displayName).font(.callout).foregroundStyle(Paper.ink)
                            Spacer(minLength: 8)
                            if circle.isOwner && !member.isOwner && !member.isLocalUser {
                                Button(String(localized: "Remove")) {
                                    pendingAction = .removeMember(circle: circle, member: member)
                                }
                                .buttonStyle(.plain).font(.caption).foregroundStyle(Paper.muted).disabled(isBusy)
                                .accessibilityLabel(String(localized: "Remove \(member.displayName)", table: "Recent"))
                                .accessibilityIdentifier("daily.groups.remove.\(circle.id).\(member.accountID)")
                            }
                        }
                    }
                }
            }
        }
        .paperWell(padding: 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("daily.groups.item.\(circle.id)")
    }

    private func runGroupAction(circleID: String, operation: @escaping @MainActor (SharingController) async throws -> Void) {
        pendingAction = nil
        guard let sharing else {
            errorMessage = String(localized: "Couldn’t update this small group right now.", table: "Recent"); return
        }
        busyCircleID = circleID; errorMessage = nil
        Task {
            defer { busyCircleID = nil }
            do { try await operation(sharing) }
            catch { errorMessage = String(localized: "Couldn’t update this small group right now.", table: "Recent") }
        }
    }
}
