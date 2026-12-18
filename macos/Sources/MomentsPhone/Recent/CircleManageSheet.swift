import MomentsCore
import SwiftUI

/// Native iPhone sheet for creating a new daily circle (with privacy promise & iCloud
/// invite link) or managing existing circles (members, invite link, leave/dissolve).
struct CircleManageSheet: View {
    enum Mode: Equatable { case create(sendAfterCreating: Bool), manage }

    let mode: Mode; let circles: [PhoneDailyCircleInfo]
    let onCreate: (_ name: String) async throws -> PhoneDailyCircleInfo; let onInvite: (_ circleID: String) async throws -> Void
    let onRemoveMember: (_ accountID: String, _ circleID: String) async throws -> Void
    let onLeave: (_ circleID: String) async throws -> Void; let onDissolve: (_ circleID: String) async throws -> Void
    let onClose: () -> Void

    @State private var circleName = ""; @State private var isWorking = false
    @State private var errorMessage: String?; @State private var pendingRemovalCircle: PhoneDailyCircleInfo?

    var body: some View {
        PhoneNavigationSheet {
            PhoneSheetPage {
                VStack(alignment: .leading, spacing: 16) {
                    if let errorMessage { PaperStatus(.problem, errorMessage) }
                    if case .create(let sendAfterCreating) = mode { createContent(sendAfterCreating: sendAfterCreating) } else { manageContent }
                }
            }
            .navigationTitle(mode == .manage ? Text("Manage Circles", tableName: "Recent") : Text("New Daily Circle", tableName: "Recent"))
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close, action: onClose).accessibilityIdentifier("circle.manage.close") } }
        }
        .confirmationDialog(confirmDialogTitle, isPresented: Binding(get: { pendingRemovalCircle != nil }, set: { if !$0 { pendingRemovalCircle = nil } }), titleVisibility: .visible) {
            if let circle = pendingRemovalCircle {
                Button(
                    circle.isOwnedByMe ? String(localized: "Dissolve Circle", table: "Recent") : String(localized: "Leave Circle", table: "Recent"),
                    role: .destructive
                ) { performLeaveOrDissolve(circle) }
                Button("Cancel", role: .cancel) { pendingRemovalCircle = nil }
            }
        } message: {
            if let circle = pendingRemovalCircle {
                Text(circle.isOwnedByMe
                    ? "This removes the circle and its daily photos for everyone. Copies already kept in chapters stay untouched."
                    : "Photos from this circle will be removed from your daily stream. Copies already kept in your chapters stay untouched.", tableName: "Recent")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("circle.manage.sheet")
    }

    private var confirmDialogTitle: Text {
        guard let c = pendingRemovalCircle else { return Text("Manage Circles", tableName: "Recent") }
        return c.isOwnedByMe ? Text("Dissolve “\(c.name)”?", tableName: "Recent") : Text("Leave “\(c.name)”?", tableName: "Recent")
    }

    @ViewBuilder
    private func createContent(sendAfterCreating: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Circle name", tableName: "Recent").font(.footnote).foregroundStyle(Paper.muted)
            TextField(String(localized: "Weekend coffee friends", table: "Recent"), text: $circleName)
                .font(.body).foregroundStyle(Paper.ink)
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous))
                .accessibilityIdentifier("circle.create.nameField")
        }

        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.shield").font(.subheadline.weight(.semibold)).foregroundStyle(Paper.positive).accessibilityHidden(true)
            Text("This circle only sees daily photos you choose to send here. It never sees your chapters, library, or people, and location coordinates and camera details are removed before sending.", tableName: "Recent")
                .font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).phoneGroup().accessibilityIdentifier("circle.privacy.promise")

        PhoneActionButton(
            sendAfterCreating ? String(localized: "Create Circle and Send", table: "Recent") : String(localized: "Create Circle", table: "Recent"),
            kind: .prominent, size: .large
        ) { submitCreate() }
        .disabled(!canCreate || isWorking)
        .accessibilityIdentifier("circle.create.submit")
    }

    @ViewBuilder
    private var manageContent: some View {
        if circles.isEmpty {
            PaperEmptyState(symbol: "person.2", title: String(localized: "No circles yet", table: "Recent"), message: String(localized: "Create a small circle to share daily photos with close friends or family.", table: "Recent"))
                .padding(.top, 24)
        } else {
            ForEach(circles) { circleCard($0) }
        }
    }

    /// Pure visibility rule for the "Remove Member" button: only circle owners may
    /// remove members, and never themselves (including live CloudKit userRecordIDs).
    static func canRemove(member: PhoneDailyCircleInfo.Member, in circle: PhoneDailyCircleInfo) -> Bool {
        circle.isOwnedByMe && !member.isSelf && member.accountID != SyncAccountMap.localAlias
    }

    /// Serializes async circle mutations against double-taps and converts thrown errors
    /// into a user-facing message instead of silently swallowing them.
    @MainActor
    static func runMutation(
        isWorking: () -> Bool,
        setWorking: (Bool) -> Void,
        setError: (String?) -> Void,
        fallbackError: String,
        operation: () async throws -> Void
    ) async -> Bool {
        guard !isWorking() else { return false }
        setWorking(true)
        setError(nil)
        defer { setWorking(false) }
        do {
            try await operation()
            return true
        } catch {
            setError(fallbackError)
            return false
        }
    }

    private func circleCard(_ circle: PhoneDailyCircleInfo) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                DailyRecipientBadge(initials: circle.asOption.avatarInitials, avatars: [], side: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: circle.name).font(.headline).foregroundStyle(Paper.ink)
                    Text("\(circle.memberCount) members", tableName: "Recent").font(.footnote).foregroundStyle(Paper.muted).monospacedDigit()
                }
                Spacer(minLength: 8)
                if circle.isOwnedByMe { Text("Owner", tableName: "Recent").font(.caption.weight(.medium)).foregroundStyle(Paper.positive) }
            }
            if !circle.members.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Members", tableName: "Recent").font(.caption).foregroundStyle(Paper.muted)
                    ForEach(circle.members) { member in
                        HStack {
                            Text(verbatim: member.displayName).font(.subheadline).foregroundStyle(Paper.ink)
                            Spacer(minLength: 8)
                            if Self.canRemove(member: member, in: circle) {
                                Button { performRemoveMember(accountID: member.accountID, circleID: circle.id) } label: {
                                    Text("Remove Member", tableName: "Recent").font(.footnote).foregroundStyle(Paper.accent)
                                }
                                .buttonStyle(.plain)
                                .disabled(isWorking)
                            }
                        }
                    }
                }
            }
            HStack(spacing: 12) {
                if circle.isOwnedByMe {
                    Button { performInvite(circleID: circle.id) } label: {
                        Label { Text("Invite Friends via iCloud Link…", tableName: "Recent") } icon: { Image(systemName: "link.badge.plus") }
                            .font(.footnote.weight(.medium)).foregroundStyle(Paper.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(isWorking)
                    .accessibilityIdentifier("circle.manage.invite.\(circle.id)")
                }
                Spacer(minLength: 8)
                Button(role: .destructive) { pendingRemovalCircle = circle } label: {
                    Text(circle.isOwnedByMe ? "Dissolve Circle" : "Leave Circle", tableName: "Recent").font(.footnote.weight(.medium)).foregroundStyle(Paper.accent)
                }
                .buttonStyle(.plain)
                .disabled(isWorking)
                .accessibilityIdentifier("circle.manage.leaveOrDissolve.\(circle.id)")
            }
        }
        .padding(14).phoneGroup().accessibilityIdentifier("circle.manage.row.\(circle.id)")
    }

    private var canCreate: Bool { if case .valid = DailyCircleNameValidator.validate(circleName) { return true }; return false }

    private func submitCreate() {
        guard !isWorking, case .valid(let trimmed) = DailyCircleNameValidator.validate(circleName) else { return }
        Task { @MainActor in
            let ok = await Self.runMutation(
                isWorking: { isWorking },
                setWorking: { isWorking = $0 },
                setError: { errorMessage = $0 },
                fallbackError: String(localized: "Could not create circle. Check iCloud and try again.", table: "Recent")
            ) { _ = try await onCreate(trimmed) }
            if ok { onClose() }
        }
    }

    private func performInvite(circleID: String) {
        guard !isWorking else { return }
        Task { @MainActor in
            _ = await Self.runMutation(
                isWorking: { isWorking },
                setWorking: { isWorking = $0 },
                setError: { errorMessage = $0 },
                fallbackError: String(localized: "Could not open invite link. Check iCloud and try again.", table: "Recent")
            ) { try await onInvite(circleID) }
        }
    }

    private func performRemoveMember(accountID: String, circleID: String) {
        guard !isWorking else { return }
        Task { @MainActor in
            _ = await Self.runMutation(
                isWorking: { isWorking },
                setWorking: { isWorking = $0 },
                setError: { errorMessage = $0 },
                fallbackError: String(localized: "Could not update circle. Check iCloud and try again.", table: "Recent")
            ) { try await onRemoveMember(accountID, circleID) }
        }
    }

    private func performLeaveOrDissolve(_ circle: PhoneDailyCircleInfo) {
        pendingRemovalCircle = nil
        guard !isWorking else { return }
        Task { @MainActor in
            _ = await Self.runMutation(
                isWorking: { isWorking },
                setWorking: { isWorking = $0 },
                setError: { errorMessage = $0 },
                fallbackError: String(localized: "Could not update circle. Check iCloud and try again.", table: "Recent")
            ) {
                if circle.isOwnedByMe { try await onDissolve(circle.id) }
                else { try await onLeave(circle.id) }
            }
        }
    }
}
