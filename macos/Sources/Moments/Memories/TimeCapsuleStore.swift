// high-risk: migrates local letters and reports explicit capsule saves and withdrawals to phone sync
import Foundation
import MomentsCore
import SwiftData

/// Also the original, unversioned iPhone JSON representation. Keep its keys and date encoding.
struct PhoneTimeCapsuleItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var groupID, mediaID, tripID: String?
    var authorAccountID: String
    var title: String?
    var text, unlockDayKey: String
    var sealedAt, createdAt, updatedAt: Date

    func state(openedIDs: Set<String>, now: Date, calendar: Calendar, policy: CoupleRitualPolicy) -> TimeCapsuleState {
        let day = CalendarDay(isoString: unlockDayKey.trimmingCharacters(in: .whitespacesAndNewlines))
        // A stale opened ID must not bypass a later seal, even after a clock or time-zone change.
        let due = day.map { $0 <= CalendarDay(date: now, in: calendar) } ?? false
        return TimeCapsuleRules.evaluate(
            unlockDay: day, sealedAt: sealedAt, isOpened: due && openedIDs.contains(id),
            author: AuthorNames.isLocal(authorAccountID) ? .me : .partner, viewer: .me,
            now: now, calendar: calendar, policy: policy
        )
    }

    fileprivate var model: TimeCapsule {
        TimeCapsule(
            id: id, groupID: groupID, mediaID: mediaID, tripID: tripID, authorAccountID: authorAccountID,
            title: title, text: text, unlockDayKey: unlockDayKey, sealedAt: sealedAt, createdAt: createdAt, updatedAt: updatedAt
        )
    }
}

private extension TimeCapsule {
    var item: PhoneTimeCapsuleItem {
        PhoneTimeCapsuleItem(
            id: id, groupID: groupID, mediaID: mediaID, tripID: tripID, authorAccountID: authorAccountID,
            title: title, text: text, unlockDayKey: unlockDayKey, sealedAt: sealedAt, createdAt: createdAt, updatedAt: updatedAt
        )
    }
}

/// A fresh context sees changes from sync and never commits an unrelated edit in progress.
@MainActor
final class TimeCapsuleStore {
    static let legacyKey = "moments.capsules.localItems"
    private let container: ModelContainer
    private let onLocalSave: (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void

    init(container: ModelContainer, onLocalSave: @escaping (Set<SyncRecordKey>, Set<SyncRecordKey>) -> Void) {
        self.container = container
        self.onLocalSave = onLocalSave
    }

    /// Retire the source and insert the letters in ONE store transaction. Until it commits
    /// the original decision remains intact. A later withdrawal cannot be re-imported.
    /// A restored copy with an already synced ID never overwrites the current model.
    func migrateLegacyLetters(decisions: LibraryDecisions, save: (ModelContext) -> Bool = { $0.saveOrReport() }) {
        let key = Self.legacyKey
        let context = ModelContext(container)
        context.autosaveEnabled = false
        do {
            guard let source = try context.fetch(FetchDescriptor<LocalDecision>(predicate: #Predicate { $0.key == key })).first,
                  let raw = LibraryDecisions.decode(source.value) as? String else { return }
            let letters = try JSONDecoder().decode([PhoneTimeCapsuleItem].self, from: Data(raw.utf8))
            var existing = [String: PhoneTimeCapsuleItem]()
            for row in try context.fetch(FetchDescriptor<TimeCapsule>()) { existing[row.id] = row.item }
            var inserted = Set<SyncRecordKey>()
            var conflict = false
            for letter in letters {
                if let prior = existing[letter.id] {
                    if prior != letter { conflict = true }
                    continue
                }
                existing[letter.id] = letter
                context.insert(letter.model)
                if AuthorNames.isLocal(letter.authorAccountID) { inserted.insert(.init(.timeCapsule, letter.id)) }
            }
            if conflict {
                // Keep the original bytes locally for recovery without replaying them on each launch.
                source.key = key + ".conflict." + UUID().uuidString
            } else {
                context.delete(source)
            }
            guard save(context) else { context.rollback(); return }
            decisions.applyPersistedValue(nil, forKey: key, container: container)
            if !inserted.isEmpty { onLocalSave(inserted, []) }
        } catch {
            MomentsLog.error(.decisions, "capsule-migration-failed")
        }
    }

    #if DEBUG
    func seedIfEmpty(_ letters: [PhoneTimeCapsuleItem]) {
        guard !container.configurations.isEmpty, container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }
        let context = ModelContext(container)
        guard !letters.isEmpty, (try? context.fetchCount(FetchDescriptor<TimeCapsule>())) == 0 else { return }
        for letter in letters { context.insert(letter.model) }
        context.saveOrReport()
    }
    #endif

    func load(now: Date, calendar: Calendar) -> [PhoneTimeCapsuleItem] {
        let context = ModelContext(container)
        do {
            return try context.fetch(FetchDescriptor<TimeCapsule>(sortBy: [SortDescriptor(\.createdAt)])).map { row in
                var item = row.item
                if !AuthorNames.isLocal(item.authorAccountID) {
                    switch item.state(openedIDs: [], now: now, calendar: calendar, policy: .default) {
                    case .readyToOpen, .opened: break
                    case .notSealed, .sealed:
                        // The chapter may give the letter away just as its words do.
                        item.text = ""; item.tripID = nil
                    }
                }
                return item
            }
        } catch {
            MomentsLog.error(.decisions, "capsule-fetch-failed")
            return []
        }
    }

    private func retractable(
        id: String, in context: ModelContext, now: Date, calendar: Calendar, policy: CoupleRitualPolicy
    ) -> TimeCapsule? {
        let query = FetchDescriptor<TimeCapsule>(predicate: #Predicate { $0.id == id })
        guard let row = try? context.fetch(query).first, AuthorNames.isLocal(row.authorAccountID),
              row.item.state(openedIDs: [], now: now, calendar: calendar, policy: policy).canUndoSeal else { return nil }
        return row
    }

    /// `tripID` is the chapter the letter is about; nil takes an earlier choice back.
    func seal(
        editingID: String?, title: String?, text: String, tripID: String?, unlockDay: CalendarDay,
        now: Date, calendar: Calendar, policy: CoupleRitualPolicy
    ) -> PhoneTimeCapsuleItem? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, case .valid = TimeCapsuleRules.validateUnlockDay(unlockDay, sealedAt: now, calendar: calendar) else { return nil }
        let context = ModelContext(container)
        let row: TimeCapsule
        if let editingID {
            guard let existing = retractable(id: editingID, in: context, now: now, calendar: calendar, policy: policy) else { return nil }
            row = existing
            row.text = body
            row.unlockDayKey = unlockDay.isoString
            row.sealedAt = now
            row.updatedAt = .edited(after: row.updatedAt, now: now)
        } else {
            row = TimeCapsule(text: body, unlockDayKey: unlockDay.isoString, sealedAt: now, createdAt: now, updatedAt: now)
            context.insert(row)
        }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        row.title = trimmed?.isEmpty == false ? trimmed : nil
        row.tripID = tripID
        guard context.saveOrReport() else { context.rollback(); return nil }
        onLocalSave([.init(.timeCapsule, row.id)], [])
        return row.item
    }

    func withdraw(id: String, now: Date, calendar: Calendar, policy: CoupleRitualPolicy) -> Bool {
        let context = ModelContext(container)
        guard let row = retractable(id: id, in: context, now: now, calendar: calendar, policy: policy) else { return false }
        context.delete(row)
        guard context.saveOrReport() else { context.rollback(); return false }
        onLocalSave([], [.init(.timeCapsule, id)])
        return true
    }
}
