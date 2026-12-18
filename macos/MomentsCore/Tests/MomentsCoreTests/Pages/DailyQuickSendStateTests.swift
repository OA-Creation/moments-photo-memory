import Foundation
import Testing
@testable import MomentsCore

@Suite("DailyQuickSendState")
struct DailyQuickSendStateTests {
    private let now = Date(timeIntervalSince1970: 1_765_000_000)

    private var coupleOption: DailyRecipientOption {
        DailyRecipientOption(recipient: .couple, name: "Us", kind: .couple, memberCount: 2, avatarInitials: ["M", "Y"])
    }

    private var friendsOption: DailyRecipientOption {
        DailyRecipientOption(
            recipient: .circle(id: "friends"),
            name: "Close Friends",
            kind: .group,
            memberCount: 3,
            avatarInitials: ["J", "M"],
            lastSentAt: now.addingTimeInterval(-600)
        )
    }

    private var familyOption: DailyRecipientOption {
        DailyRecipientOption(
            recipient: .circle(id: "family"),
            name: "Family",
            kind: .group,
            memberCount: 3,
            avatarInitials: ["M", "D"],
            lastSentAt: now.addingTimeInterval(-3_600)
        )
    }

    @Test("Defaults to couple on first send, remembers within 30 minutes, falls back on expiry or cold launch")
    func defaultRecipientResolutionAndFallback() {
        let first = DailyQuickSendState(
            hasPartnerShare: true,
            circles: [friendsOption, familyOption],
            coupleOption: coupleOption,
            now: now
        )
        #expect(first.selectedRecipients == [.couple])
        #expect(first.controlMode == .single(coupleOption))
        #expect(!first.showsCheckmark)

        let withinWindow = DailyRecipientPolicy.Memory(
            recipients: [.circle(id: "friends")],
            sentAt: now.addingTimeInterval(-10 * 60)
        )
        let warm = DailyQuickSendState(
            hasPartnerShare: true,
            circles: [friendsOption, familyOption],
            coupleOption: coupleOption,
            isColdLaunch: false,
            lastSend: withinWindow,
            now: now
        )
        #expect(warm.selectedRecipients == [.circle(id: "friends")])
        #expect(warm.controlMode == .single(friendsOption))

        let expired = DailyRecipientPolicy.Memory(
            recipients: [.circle(id: "friends")],
            sentAt: now.addingTimeInterval(-31 * 60)
        )
        let afterExpiry = DailyQuickSendState(
            hasPartnerShare: true,
            circles: [friendsOption, familyOption],
            coupleOption: coupleOption,
            isColdLaunch: false,
            lastSend: expired,
            now: now
        )
        #expect(afterExpiry.selectedRecipients == [.couple])

        let cold = DailyQuickSendState(
            hasPartnerShare: true,
            circles: [friendsOption, familyOption],
            coupleOption: coupleOption,
            isColdLaunch: true,
            lastSend: withinWindow,
            now: now
        )
        #expect(cold.selectedRecipients == [.couple])
    }

    @Test("Without partner share requires recipient selection before sending")
    func noPartnerShareNeedsPicker() {
        let state = DailyQuickSendState(
            hasPartnerShare: false,
            circles: [],
            now: now
        )
        #expect(state.requiresPickerBeforeSend)
        #expect(state.controlMode == .chooseRecipient)
        #expect(!state.showsCheckmark)
    }

    @Test("Only me morphs paper plane to checkmark and strips shared targets")
    func onlyMeMorphsToCheckmark() {
        var state = DailyQuickSendState(
            hasPartnerShare: true,
            circles: [friendsOption],
            coupleOption: coupleOption,
            now: now
        )
        state.selectOnlyMe()
        #expect(state.showsCheckmark)
        #expect(state.controlMode == .onlyMe)
        #expect(state.fanOutTargets == [.onlyMe])

        state.toggleRecipient(.circle(id: "friends"))
        #expect(!state.showsCheckmark)
        #expect(state.selectedRecipients == [.circle(id: "friends")])
        #expect(state.controlMode == .single(friendsOption))
    }

    @Test("Multi-select toggles circles and reports multiple control mode")
    func multiSelectToggles() {
        var state = DailyQuickSendState(
            hasPartnerShare: true,
            circles: [friendsOption, familyOption],
            coupleOption: coupleOption,
            now: now
        )
        state.toggleRecipient(.circle(id: "friends"))
        #expect(state.selectedRecipients == [.couple, .circle(id: "friends")])
        #expect(state.controlMode == .multiple([coupleOption, friendsOption]))
        #expect(state.fanOutTargets == [.couple, .circle(id: "friends")])

        state.toggleRecipient(.couple)
        #expect(state.selectedRecipients == [.circle(id: "friends")])
        #expect(state.controlMode == .single(friendsOption))
    }

    @Test("On-device auto-match shows removable chips, degrades group photos, and never overrides manual selection")
    func autoMatchChipsAndManualProtection() {
        var state = DailyQuickSendState(
            hasPartnerShare: true,
            circles: [friendsOption, familyOption],
            coupleOption: coupleOption,
            now: now
        )
        let groupResolution = PersonBindingResolution(
            matchedPersonIDs: ["p-partner", "p-friend"],
            targets: [.partner, .circle("friends")],
            deliveryMode: .preselectConfirm,
            degradedFromAutoSend: true,
            partnerAutoSendEligibleAlone: true
        )
        let applied = state.applyAutomaticMatch(resolution: groupResolution, matchedNames: ["Lina", "Jie"])
        #expect(applied)
        #expect(state.isAutoPreselected)
        #expect(state.isDegradedGroupPhoto)
        #expect(state.controlMode == .autoPreselectChips([coupleOption, friendsOption]))
        #expect(state.matchedPersonNames == ["Lina", "Jie"])

        // Removing the friend chip restores partner-only eligibility and clears degradation.
        state.removeAutoSelectedChip(.circle(id: "friends"))
        #expect(state.selectedRecipients == [.couple])
        #expect(!state.isDegradedGroupPhoto)
        #expect(state.hasManualSelection)

        // Late async match must never override after the user removed a chip.
        let lateApplied = state.applyAutomaticMatch(resolution: groupResolution, matchedNames: ["Lina", "Jie"])
        #expect(!lateApplied)
        #expect(state.selectedRecipients == [.couple])

        // Removing the last chip falls back cleanly to Only Me.
        state.removeAutoSelectedChip(.couple)
        #expect(state.showsCheckmark)
        #expect(state.controlMode == .onlyMe)
    }

    @Test("Three or more auto-matched targets collapse into multiple pill")
    func threeAutoMatchedTargetsCollapse() {
        var state = DailyQuickSendState(
            hasPartnerShare: true,
            circles: [friendsOption, familyOption],
            coupleOption: coupleOption,
            now: now
        )
        let threeTargets = PersonBindingResolution(
            matchedPersonIDs: ["p1", "p2", "p3"],
            targets: [.partner, .circle("friends"), .circle("family")],
            deliveryMode: .preselectConfirm,
            degradedFromAutoSend: true
        )
        let applied = state.applyAutomaticMatch(resolution: threeTargets, matchedNames: ["A", "B", "C"])
        #expect(applied)
        #expect(state.controlMode == .multiple([coupleOption, friendsOption, familyOption]))
    }

    @Test("UndoSendBannerState clamps progress and rounds remaining seconds up")
    func undoBannerStateFormatting() {
        let active = UndoSendBannerState(
            draftID: "d1",
            recipientNames: ["Us"],
            avatarInitials: ["M", "S"],
            isCoupleOnly: true,
            remainingSeconds: 3.1,
            progress: 0.62
        )
        #expect(active.displayCountdownSeconds == 4)
        #expect(active.canUndo)
        #expect(active.isCoupleOnly)
        #expect(active.avatarInitials == ["M", "S"])

        let friendOnly = UndoSendBannerState(
            draftID: "d2",
            recipientNames: ["Coffee"],
            avatarInitials: ["C"],
            remainingSeconds: 4.0,
            progress: 0.8
        )
        #expect(!friendOnly.isCoupleOnly)

        let expired = UndoSendBannerState(
            draftID: "d1",
            recipientNames: ["Us"],
            remainingSeconds: 0,
            progress: -0.2
        )
        #expect(expired.displayCountdownSeconds == 0)
        #expect(expired.progress == 0)
        #expect(!expired.canUndo)

        let rejected = UndoSendBannerState(
            draftID: "d1",
            recipientNames: ["Us"],
            remainingSeconds: 0.2,
            progress: 0.04,
            undoRejected: true
        )
        #expect(!rejected.canUndo)
    }

    @Test("DailyCircleNameValidator trims newlines and rejects empty or oversized names")
    func circleNameValidation() {
        #expect(DailyCircleNameValidator.validate("   \n ") == .empty)
        #expect(DailyCircleNameValidator.validate("  Weekend\nCoffee ") == .valid("Weekend Coffee"))
        let tooLong = String(repeating: "a", count: DailyCircleNameValidator.maxLength + 1)
        #expect(DailyCircleNameValidator.validate(tooLong) == .tooLong(maxLength: DailyCircleNameValidator.maxLength))
    }
}
