// high-risk: sharing: puts somebody out of a chapter with friends, and takes out the photos they leave behind
import Foundation

extension FriendPeopleModel {
    /// Shows first what goes and what stays.
    public func askToRemove(_ person: Person) {
        guard mayRemove, let look, let member = person.member, look.members.contains(member) else { return }
        let photos = member.account.map(look.photos) ?? []
        // Without a readable record of theirs nobody can tell which go.
        let record = member.account.map { FriendRecordName.writer(account: $0, zoneName: zone.zoneName) }
        let isClear = record != nil && !look.chapter.unavailable.contains { $0.name == record }
        question = Question(kind: .remove(photos: isClear ? photos.count : nil), name: person.name, member: member, photos: photos)
    }

    public func cancelQuestion() { question = nil }

    /// The person's yes to a question that was shown. It counts once, also if
    /// the alert went away first or a look is under way: then it waits.
    @discardableResult
    public func accept(_ asked: Question) -> Task<Void, Never>? {
        guard accepted != asked.id, !work.isClosed else { return nil }
        accepted = asked.id
        if question == asked { question = nil }
        return Task {
            await self.work.idle()
            await self.carryOut(asked)
        }
    }

    func confirm(_ asked: Question) async { await accept(asked)?.value }

    private func carryOut(_ asked: Question) async {
        switch asked.kind {
        case .first(let card): await goOn(with: card, shown: asked.photos)
        case .remove:
            guard let member = asked.member else { return }
            await end(of: member.account, name: asked.name, photos: asked.photos, wasRemoved: true, isNew: true) { look in
                // Another look came while the question stood there.
                guard look.members.contains(member), member.account.map({ look.photos(of: $0).isSubset(of: asked.photos) }) ?? true else {
                    return .changed
                }
                return try await self.door.remove(member, seen: look)
            }
        }
    }

    /// "Remove photos", "Continue" or "Check" on a card. "Check" only finds
    /// out: photos go after a tap that named them.
    public func goOn(with card: Card) async {
        await work.idle()
        guard cards.contains(card) else { return }
        if card.kind == .notSettled || look == nil {
            await refresh()
            guard card.kind == .notSettled, cards.contains(card), let look, let note = card.note, look.standing(of: note) == .toEnd else { return }
        }
        await goOn(with: card, shown: card.account.flatMap { look?.photos(of: $0) } ?? [])
    }

    private func goOn(with card: Card, shown photos: Set<String>) async {
        let wasRemoved = if case .photosLeft(_, let removed) = card.kind { removed } else { card.note?.kind == .remove }
        await end(of: card.account, name: card.name, photos: photos, wasRemoved: wasRemoved, isNew: false) { look in
            try await self.clear(card, seen: look)
        }
    }

    public func keepForNow(_ card: Card) {
        guard case .gone = card.kind, let person = card.account else { return }
        kept.insert(person)
        load()
    }

    /// Everything that may delete photos goes through here, one at a time in
    /// the chapter, also with what the pages take out.
    /// - Parameter isNew: a removal that was just confirmed. Then a card says
    ///   what isn't settled of it; for a card, that nothing came of the tap.
    private func end(
        of person: String?, name: String?, photos: Set<String>, wasRemoved: Bool, isNew: Bool,
        _ step: @escaping @MainActor (FriendPeopleLook) async throws -> FriendDepartureOutcome?
    ) async {
        await work.run {
            guard let look = self.look, self.writing.deletion(in: self.zone.zoneName) == nil else { return self.couldNotBegin() }
            self.begin()
            self.look = nil
            self.writing.setDeletion(MyWritingDeletion(name: FriendRecordName.heading), in: self.zone.zoneName)
            var isOpen = false, isChanged = false, isOver = false, why: Notice?
            do {
                switch try await step(look) {
                case .done(let unclear)?, .tidied(let unclear)?, .stillIn(let unclear)?, .back(let unclear)?:
                    isOver = true
                    self.writing.tellPages(gone: photos)
                    if unclear > 0 { self.told = [self.card(.photosLeft(nil, wasRemoved: wasRemoved), of: person, name: name)] }
                case .out?:
                    isOver = true
                    self.told = [self.card(.photosLeft(nil, wasRemoved: wasRemoved), of: person, name: name)]
                case .changed?: isChanged = true
                case .notKnown(_, let trouble)?:
                    isOpen = (try? self.door.notes())?.contains { $0.person == person } != true
                    why = Self.notice(trouble)
                case .outdated?, nil: break
                }
            } catch { why = Self.notice(error) }
            self.writing.setDeletion(nil, in: self.zone.zoneName)
            await self.lookAfter(isOpen: isOpen, why: why ?? .failed) { (now: FriendPeopleLook) in
                guard !isOver else { return false }
                guard let person else { return true }
                let isIn = now.members.contains { $0.account == person && $0.isIn }
                guard isIn, isChanged, photos.isSubset(of: now.chapter.names) else {
                    let card = self.cards.first { $0.account == person }
                    return card.map { !isNew && $0.kind != .notSettled } ?? (isIn || !now.photos(of: person).isEmpty)
                }
                self.told = [self.card(.stillIn, of: person, name: name)]
                self.load()
                return false
            }
            for page in self.pages.compactMap(\.model) { await page.refresh() }
        }
    }
}
