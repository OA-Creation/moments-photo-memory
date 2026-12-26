// high-risk: carries out what a person did on the newest state of Mine

extension Mine {
    /// Carries out one act. `state` is the number this commit will have.
    public mutating func replay(_ act: Act, state: Int) {
        let stamp = Stamp(device: act.device, number: act.number, state: state)
        switch act.kind {
        case .add(let chapter):
            if self.chapter(chapter.id) == nil { set(.chapter(chapter)) }
        case .found(let photo, let chapter):
            found(photo, chapter, stamp)
        case .file(let photo, let chapter, let saw):
            file(photo, chapter, saw, stamp)
        case .show(let photo, let chapter, let saw):
            guard filing(photo)?.chapter == chapter, mayOpen(.thing(photo), saw) else { return }
            set(.pass(Pass(thing: photo, chapter: chapter, byHand: true, stamp: stamp)))
            setWaiting(photo, false)
        case .takeBack(let closing):
            close(closing)
        case .giveBack(let closing, let saw):
            giveBack(closing, saw)
        case .connect(let connection):
            set(.connection(connection))
        case .share(let chapter, let connection, let saw, let state):
            guard self.chapter(chapter) != nil, self.connection(connection) != nil,
                  mayOpen(.grant(chapter: chapter, connection: connection), saw) else { return }
            var grant = grant(chapter, connection) ?? Grant(chapter: chapter, connection: connection, sights: [])
            grant.sights.append(Sight(state: state, device: act.device, number: act.number))
            set(.grant(grant))
        }
    }

    /// An opening counts only if the person knew of every closing.
    private func mayOpen(_ target: Closing.Target, _ saw: Set<MineID>) -> Bool {
        closings(of: target).isSubset(of: saw)
    }

    // MARK: The machine

    private mutating func found(_ photo: Photo, _ chapter: MineID, _ stamp: Stamp) {
        guard self.photo(photo.id) == nil else { return }
        set(.photo(photo))
        guard self.chapter(chapter) != nil else { return }
        let shared = !grants(of: chapter).isEmpty
        set(.filing(Filing(photo: photo.id, chapter: chapter, byHand: false, waiting: shared)))
        if !shared {
            set(.pass(Pass(thing: photo.id, chapter: chapter, byHand: false, stamp: stamp)))
        }
    }

    // MARK: Filing by hand

    private mutating func file(_ photo: MineID, _ chapter: MineID, _ saw: Set<MineID>?, _ stamp: Stamp) {
        guard self.photo(photo) != nil, self.chapter(chapter) != nil else { return }
        remove(.pass(photo))
        set(.filing(Filing(photo: photo, chapter: chapter, byHand: true, waiting: false)))
        if let saw, mayOpen(.thing(photo), saw) {
            set(.pass(Pass(thing: photo, chapter: chapter, byHand: true, stamp: stamp)))
        }
    }

    // MARK: Taking out and giving back

    private mutating func close(_ closing: Closing) {
        guard records[.closing(closing.id)] == nil else { return }
        set(.closing(closing))
        switch closing.target {
        case .thing(let thing):
            remove(.pass(thing))
            setWaiting(thing, false)
        case .grant(let chapter, let connection):
            remove(.grant(chapter: chapter, connection: connection))
        }
    }

    private mutating func giveBack(_ closing: Closing, _ saw: Set<MineID>) {
        guard mayOpen(closing.target, saw) else { return }
        switch (closing.target, closing.taken) {
        case (.grant(let chapter, let connection), .grant(let grant)):
            guard self.connection(connection) != nil, self.grant(chapter, connection) == nil else { return }
            set(.grant(grant))
        case (.thing(let photo), .pass(let pass)):
            guard self.pass(photo) == nil, pass.chapter == filing(photo)?.chapter else { return }
            set(.pass(pass))
        case (.thing(let photo), .waiting):
            if pass(photo) == nil { setWaiting(photo, true) }
        default:
            return
        }
    }

    // MARK: Steps

    private mutating func setWaiting(_ photo: MineID, _ waiting: Bool) {
        guard var filing = filing(photo), filing.waiting != waiting else { return }
        filing.waiting = waiting
        set(.filing(filing))
    }
}
