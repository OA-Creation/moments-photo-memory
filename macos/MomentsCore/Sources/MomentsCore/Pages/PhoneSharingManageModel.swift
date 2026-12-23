import Foundation

/// Pure state machine for the iPhone sharing management subpage and chapter
/// picker (PS-1 / PS-4 / PS-5): role gating, button states, exit prompts and
/// chapter collapse policy without SwiftUI or SwiftData.
public enum PhoneSharingManageModel {
    public enum Role: Equatable, Sendable { case none, owner, partner }
    public enum Mode: Equatable, Sendable { case unavailable, notShared, invited, owner, partner }
    public enum ExitAction: Equatable, Sendable { case leave, stopSharing, withdrawInvitation }
    public enum ExitPrompt: Equatable, Sendable { case unavailable, blockedOffline, confirmDirect, confirmWithUnsent(Int) }

    public struct SelectionDelta: Equatable, Sendable {
        public var toShare, toUnshare: Set<String>
        public init(toShare: Set<String>, toUnshare: Set<String>) { self.toShare = toShare; self.toUnshare = toUnshare }
        public var isEmpty: Bool { toShare.isEmpty && toUnshare.isEmpty }
        public var requiresUnshareConfirmation: Bool { !toUnshare.isEmpty }
    }

    public struct Inputs: Equatable, Sendable {
        public var account: SyncStatusFacts.Account
        public var phase: SyncStatusFacts.Sharing
        public var role: Role
        public var ownChapterIDs: [String]
        public var sharedTripIDs, selectedTripIDs: Set<String>
        public var unsentCount, collapseThreshold: Int
        public var isOffline, isBusy, isChapterListExpanded: Bool

        public init(
            account: SyncStatusFacts.Account = .signedIn, phase: SyncStatusFacts.Sharing = .none, role: Role = .none,
            ownChapterIDs: [String] = [], sharedTripIDs: Set<String> = [], selectedTripIDs: Set<String> = [],
            unsentCount: Int = 0, isOffline: Bool = false, isBusy: Bool = false,
            collapseThreshold: Int = 6, isChapterListExpanded: Bool = false
        ) {
            self.account = account; self.phase = phase; self.role = role
            self.ownChapterIDs = ownChapterIDs; self.sharedTripIDs = sharedTripIDs; self.selectedTripIDs = selectedTripIDs
            self.unsentCount = max(0, unsentCount); self.isOffline = isOffline; self.isBusy = isBusy
            self.collapseThreshold = max(1, collapseThreshold); self.isChapterListExpanded = isChapterListExpanded
        }
    }

    public struct State: Equatable, Sendable {
        public var mode: Mode
        public var canOfferSharing, isOffline, isBusy, isChapterListExpanded: Bool
        public var selectedOwnTripIDs: Set<String>
        public var unsharedOwnChapterIDs: [String]
        public var collapseThreshold, unsentCount: Int
        private var ready: Bool { !isOffline && !isBusy }
        public var canInvite: Bool { mode == .notShared && ready && !selectedOwnTripIDs.isEmpty }
        public var canResendInvitation: Bool { mode == .invited && ready }
        public var canWithdrawInvitation: Bool { mode == .invited && ready }
        public var canAddChapters: Bool { mode == .owner && ready && !unsharedOwnChapterIDs.isEmpty }
        public var canUnshareChapter: Bool { mode == .owner && ready }
        public var canStopSharing: Bool { mode == .owner && ready }
        public var canLeaveSharing: Bool { mode == .partner && ready }

        public func exitPrompt(for action: ExitAction) -> ExitPrompt {
            guard !isBusy else { return .unavailable }
            switch (mode, action) {
            case (.partner, .leave): return isOffline ? .blockedOffline : (unsentCount > 0 ? .confirmWithUnsent(unsentCount) : .confirmDirect)
            case (.owner, .stopSharing), (.invited, .withdrawInvitation): return isOffline ? .blockedOffline : .confirmDirect
            default: return .unavailable
            }
        }

        public func visibleChapterCount(total: Int) -> Int {
            let safe = max(0, total)
            return (isChapterListExpanded || safe <= collapseThreshold) ? safe : collapseThreshold
        }
        public func hiddenChapterCount(total: Int) -> Int { max(0, max(0, total) - visibleChapterCount(total: total)) }
        public func showsExpandToggle(total: Int) -> Bool { hiddenChapterCount(total: total) > 0 }
    }

    public static func evaluate(_ inputs: Inputs) -> State {
        let mode: Mode = {
            guard inputs.account == .signedIn else { return .unavailable }
            switch inputs.phase {
            case .none: return .notShared
            case .invited: return inputs.role == .partner ? .partner : .invited
            case .joining, .joined: return inputs.role == .owner ? .owner : (inputs.role == .partner ? .partner : .notShared)
            }
        }()
        return State(
            mode: mode, canOfferSharing: inputs.account == .signedIn && mode != .partner,
            isOffline: inputs.isOffline, isBusy: inputs.isBusy, isChapterListExpanded: inputs.isChapterListExpanded,
            selectedOwnTripIDs: inputs.selectedTripIDs.intersection(inputs.ownChapterIDs),
            unsharedOwnChapterIDs: inputs.ownChapterIDs.filter { !inputs.sharedTripIDs.contains($0) },
            collapseThreshold: inputs.collapseThreshold, unsentCount: inputs.unsentCount
        )
    }

    /// What the person ticked and unticked in the picker, and nothing else.
    /// Sharing, and which chapters are on this device, can change while the
    /// picker is open, in any order. The rest follows what is shared now, so
    /// only a chapter the person unticked themselves can stop being shared.
    public struct ChapterPick: Equatable, Sendable {
        private var ticked: Set<String> = []
        private var unticked: Set<String> = []

        public init() {}

        /// The ticks shown in the list, which holds only `ownChapterIDs`.
        public func chosen(shared: Set<String>, ownChapterIDs: Set<String>) -> Set<String> {
            shared.union(ticked).subtracting(unticked).intersection(ownChapterIDs)
        }

        public mutating func set(_ ids: Set<String>, chosen: Bool, shared: Set<String>) {
            if chosen {
                unticked.subtract(ids)
                ticked.formUnion(ids.subtracting(shared))
            } else {
                ticked.subtract(ids)
                unticked.formUnion(ids.intersection(shared))
            }
        }

        public func delta(shared: Set<String>, ownChapterIDs: Set<String>) -> SelectionDelta {
            selectionDelta(initialShared: shared, draftSelection: chosen(shared: shared, ownChapterIDs: ownChapterIDs),
                           ownChapterIDs: ownChapterIDs)
        }
    }

    public static func selectionDelta(initialShared: Set<String>, draftSelection: Set<String>, ownChapterIDs: Set<String>) -> SelectionDelta {
        let before = initialShared.intersection(ownChapterIDs), after = draftSelection.intersection(ownChapterIDs)
        return SelectionDelta(toShare: after.subtracting(before), toUnshare: before.subtracting(after))
    }
}
