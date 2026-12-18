import Foundation
import MomentsCore

/// What the two people are called next to what they wrote. Each Mac keeps
/// its own pair in UserDefaults (Settings › Sharing); nothing here is stored
/// with the memories or synced, so renaming changes every label at once.
enum AuthorNames {
    static let myNameKey = "moments.people.myName"
    static let partnerNameKey = "moments.people.partnerName"

    /// The person using this Mac: records written here carry
    /// `MomentsAccount.localID`, and records from before accounts carry none.
    static func isLocal(_ accountID: String?) -> Bool {
        accountID == nil || accountID == MomentsAccount.localID
    }

    /// The label for one side: the name typed in Settings, or "Me" / "Partner".
    static func label(isOwn: Bool, myName: String, partnerName: String) -> String {
        let typed = (isOwn ? myName : partnerName).trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        return isOwn ? String(localized: "Me") : String(localized: "Partner")
    }

    static func label(isOwn: Bool, defaults: UserDefaults = .standard) -> String {
        label(
            isOwn: isOwn,
            myName: defaults.string(forKey: myNameKey) ?? "",
            partnerName: defaults.string(forKey: partnerNameKey) ?? ""
        )
    }
}

extension Memory {
    /// Written by the person using this Mac. A memory with no account is one
    /// from before accounts, whose `author` still says who wrote it.
    var isOwn: Bool {
        if let authorAccountID { return authorAccountID == MomentsAccount.localID }
        return author == .me
    }
}

extension MediaItem {
    /// Every memory on the photo with words in it, oldest first, from both people.
    var writtenMemories: [Memory] {
        memories
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// Written memories whose text may be searched without spoiling a partner's
    /// sealed blind-box memory before this person saves an own memory.
    var searchableMemories: [Memory] {
        let hasOwn = hasOwnWrittenMemory
        return writtenMemories.filter { memory in
            memory.isOwn || !memory.isSealedUntilBothWritten || hasOwn
        }
    }

    /// The memory this Mac's person edits on the photo: their newest one.
    var ownMemory: Memory? {
        memories.filter(\.isOwn).max { $0.updatedAt < $1.updatedAt }
    }

    var hasWrittenMemory: Bool {
        memories.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var hasOwnWrittenMemory: Bool {
        memories.contains { $0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var hasPartnerWrittenMemory: Bool {
        memories.contains { !$0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// Shared blind-box masking policy backed by `MomentsCore.BlindBoxRules` and
/// gated by `CoupleRitualsFlag`. Reused across Chapters/Timeline, Year Recap,
/// exports, and Recent so sealed partner memories are never spoiled, translated,
/// or exported until this person also saves a non-empty memory on the same photo.
enum BlindBoxVisibility {
    /// Approved spoiler-free placeholder localized in `Recent.xcstrings` (`P-Couple-A`).
    static var sealedPartnerPlaceholder: String {
        String(localized: "Already written — yours and theirs open together", table: "Recent")
    }

    static func shouldMaskPartner(
        partnerText: String,
        partnerSealed: Bool,
        ownText: String?,
        ownSealed: Bool = false,
        surface: MemoryDisplaySurface,
        enabled: Bool = CoupleRitualsFlag.isEnabled,
        policy: CoupleRitualPolicy = .default
    ) -> Bool {
        guard enabled else { return false }
        let input = BlindBoxInput(
            ownText: ownText,
            partnerText: partnerText,
            ownSealed: ownSealed,
            partnerSealed: partnerSealed
        )
        return BlindBoxRules.shouldMaskPartnerText(
            state: BlindBoxRules.evaluate(input),
            surface: surface,
            policy: policy
        )
    }

    static func shouldMask(
        _ memory: Memory,
        among siblings: [Memory],
        surface: MemoryDisplaySurface,
        enabled: Bool = CoupleRitualsFlag.isEnabled,
        policy: CoupleRitualPolicy = .default
    ) -> Bool {
        guard enabled, !memory.isOwn else { return false }
        let own = siblings.first { $0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return shouldMaskPartner(
            partnerText: memory.text,
            partnerSealed: memory.isSealedUntilBothWritten,
            ownText: own?.text,
            ownSealed: own?.isSealedUntilBothWritten ?? false,
            surface: surface,
            enabled: enabled,
            policy: policy
        )
    }

    static func shouldMask(
        _ memory: MemoryRecord,
        among siblings: [MemoryRecord],
        surface: MemoryDisplaySurface,
        enabled: Bool = CoupleRitualsFlag.isEnabled,
        policy: CoupleRitualPolicy = .default
    ) -> Bool {
        guard enabled, !memory.isOwn else { return false }
        let own = siblings.first { $0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return shouldMaskPartner(
            partnerText: memory.text,
            partnerSealed: memory.isSealedUntilBothWritten,
            ownText: own?.text,
            ownSealed: own?.isSealedUntilBothWritten ?? false,
            surface: surface,
            enabled: enabled,
            policy: policy
        )
    }

    static func shouldMask(
        _ snippet: TimelineMemorySnippet,
        among siblings: [TimelineMemorySnippet],
        surface: MemoryDisplaySurface,
        enabled: Bool = CoupleRitualsFlag.isEnabled,
        policy: CoupleRitualPolicy = .default
    ) -> Bool {
        guard enabled, !snippet.isOwn else { return false }
        let own = siblings.first { $0.isOwn && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return shouldMaskPartner(
            partnerText: snippet.text,
            partnerSealed: snippet.isSealedUntilBothWritten,
            ownText: own?.text,
            ownSealed: own?.isSealedUntilBothWritten ?? false,
            surface: surface,
            enabled: enabled,
            policy: policy
        )
    }

    /// Returns written memories on `item` whose text may safely be displayed or
    /// exported. Returns `item.writtenMemories` unchanged when `enabled` is false.
    static func unmaskedWrittenMemories(
        of item: MediaItem,
        surface: MemoryDisplaySurface = .detail,
        enabled: Bool = CoupleRitualsFlag.isEnabled,
        policy: CoupleRitualPolicy = .default
    ) -> [Memory] {
        let written = item.writtenMemories
        guard enabled else { return written }
        return written.filter { !shouldMask($0, among: written, surface: surface, enabled: true, policy: policy) }
    }

    /// True when `item` has at least one sealed partner memory currently masked on `surface`.
    static func hasMaskedPartnerMemory(
        on item: MediaItem,
        surface: MemoryDisplaySurface = .detail,
        enabled: Bool = CoupleRitualsFlag.isEnabled,
        policy: CoupleRitualPolicy = .default
    ) -> Bool {
        guard enabled else { return false }
        let written = item.writtenMemories
        return written.contains { shouldMask($0, among: written, surface: surface, enabled: true, policy: policy) }
    }
}
