import Foundation

/// Plain-value description of a selectable daily-share target for iPhone UI.
public struct DailyRecipientOption: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Equatable, Hashable, Sendable { case couple, direct, group, onlyMe }

    public let recipient: DailyRecipient; public let name: String; public let kind: Kind
    public let memberCount: Int; public let avatarInitials: [String]; public let lastSentAt: Date?; public let isOwnedByMe: Bool

    public var id: String {
        switch recipient {
        case .couple: return "couple"
        case .circle(let id): return "circle:\(id)"
        case .onlyMe: return "onlyMe"
        }
    }

    public init(
        recipient: DailyRecipient, name: String, kind: Kind,
        memberCount: Int = 1, avatarInitials: [String] = [],
        lastSentAt: Date? = nil, isOwnedByMe: Bool = true
    ) {
        self.recipient = recipient; self.name = name; self.kind = kind
        self.memberCount = max(1, memberCount); self.avatarInitials = avatarInitials
        self.lastSentAt = lastSentAt; self.isOwnedByMe = isOwnedByMe
    }
}

/// Visual layout mode for `RecipientSendControl`.
public enum RecipientSendControlMode: Equatable, Sendable {
    case onlyMe, chooseRecipient, single(DailyRecipientOption), multiple([DailyRecipientOption]), autoPreselectChips([DailyRecipientOption])
}

/// Pure, Linux-testable state machine for iPhone quick-send recipient selection,
/// person-binding auto-preselect chips, multi-select picker, and send CTA.
public struct DailyQuickSendState: Equatable, Sendable {
    public private(set) var availableOptions: [DailyRecipientOption]
    public private(set) var selectedRecipients: [DailyRecipient]
    public private(set) var autoSelection: RecipientAutoSelectionState
    public private(set) var matchedPersonNames: [String] = []
    public private(set) var hasPartnerShare: Bool

    public init(
        hasPartnerShare: Bool,
        circles: [DailyRecipientOption] = [],
        coupleOption: DailyRecipientOption? = nil,
        isColdLaunch: Bool = false,
        lastSend: DailyRecipientPolicy.Memory? = nil,
        now: Date = Date()
    ) {
        self.hasPartnerShare = hasPartnerShare
        let normalized = Self.normalizeOptions(hasPartnerShare: hasPartnerShare, coupleOption: coupleOption, circles: circles)
        self.availableOptions = normalized
        let resolution = DailyRecipientPolicy.resolveDefault(context: .init(
            hasPartnerShare: hasPartnerShare, availableCircleIDs: Self.circleIDs(in: normalized),
            isColdLaunch: isColdLaunch, lastSend: lastSend, now: now
        ))
        self.selectedRecipients = resolution.recipients
        self.autoSelection = RecipientAutoSelectionState(defaultTargets: resolution.recipients.compactMap(Self.personTarget(for:)))
    }

    public var availableCircleIDs: Set<String> { Self.circleIDs(in: availableOptions) }
    public var showsCheckmark: Bool { DailyRecipientPolicy.showsCheckmarkInsteadOfPaperPlane(for: selectedRecipients) }
    public var requiresPickerBeforeSend: Bool { selectedRecipients.isEmpty }
    public var hasManualSelection: Bool { autoSelection.hasManualSelection }
    public var isDegradedGroupPhoto: Bool { autoSelection.resolution?.degradedFromAutoSend == true }

    public var selectedSharedOptions: [DailyRecipientOption] {
        let byRecipient = Dictionary(uniqueKeysWithValues: availableOptions.map { ($0.recipient, $0) })
        return selectedRecipients.compactMap { byRecipient[$0] }
    }

    public var isAutoPreselected: Bool {
        guard let resolution = autoSelection.resolution, !resolution.isEmpty else { return false }
        return !showsCheckmark && !selectedSharedOptions.isEmpty
    }

    public var controlMode: RecipientSendControlMode {
        if showsCheckmark { return .onlyMe }
        let chosen = selectedSharedOptions
        guard !chosen.isEmpty else { return .chooseRecipient }
        if isAutoPreselected, chosen.count <= 2 { return .autoPreselectChips(chosen) }
        if chosen.count == 1, let single = chosen.first { return .single(single) }
        return .multiple(chosen)
    }

    public var fanOutTargets: [DailyRecipient] {
        DailyRecipientPolicy.fanOutTargets(for: selectedRecipients, hasPartnerShare: hasPartnerShare, availableCircleIDs: availableCircleIDs)
    }

    public func isSelected(_ recipient: DailyRecipient) -> Bool { selectedRecipients.contains(recipient) }

    public mutating func toggleRecipient(_ recipient: DailyRecipient) {
        if recipient == .onlyMe { selectOnlyMe(); return }
        guard availableOptions.contains(where: { $0.recipient == recipient }) else { return }
        var next = selectedRecipients.filter { $0 != .onlyMe }
        if let index = next.firstIndex(of: recipient) { next.remove(at: index) } else { next.append(recipient) }
        setManualRecipients(next)
    }

    public mutating func selectOnlyMe() {
        selectedRecipients = [.onlyMe]
        matchedPersonNames = []
        autoSelection.setManualTargets([])
    }

    public mutating func setManualRecipients(_ recipients: [DailyRecipient]) {
        let filtered = DailyRecipientPolicy.fanOutTargets(
            for: recipients, hasPartnerShare: hasPartnerShare, availableCircleIDs: availableCircleIDs
        )
        selectedRecipients = filtered
        matchedPersonNames = []
        autoSelection.setManualTargets(filtered.compactMap(Self.personTarget(for:)))
    }

    @discardableResult
    public mutating func applyAutomaticMatch(resolution: PersonBindingResolution, matchedNames: [String]) -> Bool {
        guard !autoSelection.hasManualSelection else { return false }
        let validTargets = resolution.targets.filter { target in
            switch target {
            case .partner: return hasPartnerShare
            case .circle(let id): return availableCircleIDs.contains(id)
            }
        }
        guard !validTargets.isEmpty else { return false }
        let filtered = PersonBindingResolution(
            matchedPersonIDs: resolution.matchedPersonIDs, targets: validTargets,
            deliveryMode: resolution.deliveryMode, degradedFromAutoSend: resolution.degradedFromAutoSend,
            partnerAutoSendEligibleAlone: resolution.partnerAutoSendEligibleAlone,
            hasUnboundNonPartnerPerson: resolution.hasUnboundNonPartnerPerson,
            hasNonPartnerBoundToPartner: resolution.hasNonPartnerBoundToPartner
        )
        guard autoSelection.applyAutomaticResolution(filtered) else { return false }
        selectedRecipients = validTargets.map(Self.dailyRecipient(for:))
        matchedPersonNames = matchedNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return true
    }

    public mutating func removeAutoSelectedChip(_ recipient: DailyRecipient) {
        guard let target = Self.personTarget(for: recipient) else { return }
        autoSelection.removeAutomaticTarget(target)
        let remaining = autoSelection.activeTargets.map(Self.dailyRecipient(for:))
        if remaining.isEmpty { selectedRecipients = [.onlyMe]; matchedPersonNames = [] }
        else { selectedRecipients = remaining }
    }

    public mutating func updateAvailableOptions(
        hasPartnerShare: Bool, coupleOption: DailyRecipientOption? = nil, circles: [DailyRecipientOption]
    ) {
        self.hasPartnerShare = hasPartnerShare
        availableOptions = Self.normalizeOptions(hasPartnerShare: hasPartnerShare, coupleOption: coupleOption, circles: circles)
        if !showsCheckmark {
            selectedRecipients = DailyRecipientPolicy.fanOutTargets(
                for: selectedRecipients, hasPartnerShare: hasPartnerShare, availableCircleIDs: availableCircleIDs
            )
        }
    }

    public static func dailyRecipient(for target: PersonRecipientTarget) -> DailyRecipient {
        switch target { case .partner: return .couple; case .circle(let id): return .circle(id: id) }
    }

    public static func personTarget(for recipient: DailyRecipient) -> PersonRecipientTarget? {
        switch recipient { case .couple: return .partner; case .circle(let id): return .circle(id); case .onlyMe: return nil }
    }

    private static func circleIDs(in options: [DailyRecipientOption]) -> Set<String> {
        Set(options.compactMap { if case .circle(let id) = $0.recipient { return id }; return nil })
    }

    private static func normalizeOptions(
        hasPartnerShare: Bool, coupleOption: DailyRecipientOption?, circles: [DailyRecipientOption]
    ) -> [DailyRecipientOption] {
        var result: [DailyRecipientOption] = []
        if hasPartnerShare {
            result.append(coupleOption ?? DailyRecipientOption(recipient: .couple, name: "", kind: .couple, memberCount: 2))
        }
        var seen = Set<String>()
        result.append(contentsOf: circles.filter {
            guard case .circle(let id) = $0.recipient, !id.isEmpty else { return false }
            return seen.insert(id).inserted
        }.sorted { lhs, rhs in
            let lDate = lhs.lastSentAt ?? .distantPast, rDate = rhs.lastSentAt ?? .distantPast
            if lDate != rDate { return rDate < lDate }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        })
        return result
    }
}

/// Pure display model for `UndoSendBanner` during the 5-second local undo window.
public struct UndoSendBannerState: Equatable, Sendable {
    public let draftID: String; public let recipientNames: [String]; public let avatarInitials: [String]
    public let isCoupleOnly: Bool
    public let remainingSeconds: TimeInterval; public let progress: Double; public let undoRejected: Bool

    public init(
        draftID: String, recipientNames: [String], avatarInitials: [String] = [],
        isCoupleOnly: Bool = false,
        remainingSeconds: TimeInterval, progress: Double, undoRejected: Bool = false
    ) {
        self.draftID = draftID; self.recipientNames = recipientNames; self.avatarInitials = avatarInitials
        self.isCoupleOnly = isCoupleOnly
        self.remainingSeconds = max(0, remainingSeconds); self.progress = min(1, max(0, progress))
        self.undoRejected = undoRejected
    }

    public var displayCountdownSeconds: Int { remainingSeconds > 0 ? max(1, Int(ceil(remainingSeconds))) : 0 }
    public var canUndo: Bool { !undoRejected && remainingSeconds > 0 }
}

/// Pure validator for new daily circle names (`CircleManageSheet`).
public enum DailyCircleNameValidator {
    public static let maxLength = 60
    public enum Validation: Equatable, Sendable { case valid(String), empty, tooLong(maxLength: Int) }

    public static func normalize(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func validate(_ raw: String) -> Validation {
        let trimmed = normalize(raw)
        if trimmed.isEmpty { return .empty }
        if trimmed.count > maxLength { return .tooLong(maxLength: maxLength) }
        return .valid(trimmed)
    }
}
