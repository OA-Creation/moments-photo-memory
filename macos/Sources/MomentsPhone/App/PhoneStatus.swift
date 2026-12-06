import Foundation
import MomentsCore
import Network
import Observation

/// How iCloud and sharing stand on this phone, for every page: the first
/// screen, what the Chapters page holds besides its chapters, and the
/// notices over the pages. The facts come from sharing and the network (or
/// are fixed by a demo state); what they mean is `PhoneStatusRule`'s, so no
/// page works it out itself.
@MainActor
@Observable
final class PhoneStatus {
    /// Whether this launch could connect sharing yet (`PhoneSession`).
    enum Connection: Equatable {
        /// iCloud has not said who is signed in, or no one is: the library
        /// (or the welcome, signed out) shows, nothing syncs, and the
        /// question is asked again when the network or the account changes
        /// or the app comes back to the front.
        case unknown
        /// iCloud names an account the library here does not belong to
        /// (it answered late, after the library opened as it was): the
        /// library shows but nothing syncs, and a launch that hears iCloud
        /// in time moves it aside.
        case otherAccount
        /// Sharing is connected and says how things stand.
        case connected
    }

    var connection: Connection = .unknown
    /// What this launch's own question to iCloud said, shown until sharing
    /// has read the account itself, so the first screen does not change
    /// twice; until any answer, the library shows.
    var accountHint: SyncStatusFacts.Account = .signedIn
    /// This person's memories not sent yet, for the marks on them.
    private(set) var unsentMemoryIDs: Set<String>

    @ObservationIgnored private let fixed: SyncStatusFacts?
    @ObservationIgnored private let sharing: SharingController?
    @ObservationIgnored private let network: NetworkWatch?

    /// A demo state's or a test's fixed facts.
    init(fixed facts: SyncStatusFacts, unsentMemoryIDs: Set<String> = []) {
        fixed = facts
        sharing = nil
        network = nil
        self.unsentMemoryIDs = unsentMemoryIDs
    }

    /// The facts as sharing and the network tell them.
    init(sharing: SharingController, network: NetworkWatch) {
        fixed = nil
        self.sharing = sharing
        self.network = network
        unsentMemoryIDs = []
    }

    var facts: SyncStatusFacts {
        if let fixed { return fixed }
        guard let sharing, let network else { return SyncStatusFacts(account: .checking) }
        return Self.facts(
            connection: connection,
            accountHint: accountHint,
            phase: sharing.phase,
            joining: sharing.joining,
            sync: sharing.sync,
            isOnline: network.isOnline
        )
    }

    var entry: PhoneEntry { PhoneStatusRule.entry(facts) }
    var notices: [StatusNotice] { PhoneStatusRule.notices(facts) }

    func shelf(hasChapters: Bool) -> ChaptersShelfState {
        PhoneStatusRule.shelf(facts, hasChapters: hasChapters)
    }

    /// Sharing's view, read as facts. What is still to come down and
    /// whether iCloud holds a newer format are told by the sync layer once
    /// it counts them; until then neither shows.
    static func facts(
        connection: Connection,
        accountHint: SyncStatusFacts.Account,
        phase: SharingController.Phase,
        joining: SharingController.Joining?,
        sync: CloudSyncEngine.Status,
        isOnline: Bool
    ) -> SyncStatusFacts {
        switch connection {
        case .unknown:
            return SyncStatusFacts(account: accountHint, isOnline: isOnline)
        case .otherAccount:
            return SyncStatusFacts(account: .signedIn, sharing: .none, isOnline: isOnline)
        case .connected:
            break
        }
        let unsent: Int = sync.pendingCount
        switch phase {
        case .unavailable:
            return SyncStatusFacts(account: .unavailableInThisBuild, isOnline: isOnline)
        case .checking:
            return SyncStatusFacts(account: accountHint, isOnline: isOnline)
        case .signedOut:
            return SyncStatusFacts(account: .signedOut, isOnline: isOnline)
        case .notShared:
            let sharing: SyncStatusFacts.Sharing = joining == .inProgress ? .joining : .none
            return SyncStatusFacts(account: .signedIn, sharing: sharing, isOnline: isOnline, unsent: unsent)
        case .invited:
            return SyncStatusFacts(account: .signedIn, sharing: .invited, isOnline: isOnline, unsent: unsent)
        case .shared:
            return SyncStatusFacts(account: .signedIn, sharing: .joined, isOnline: isOnline, unsent: unsent)
        }
    }
}

/// Whether the phone has a network path, kept up to date.
@MainActor
@Observable
final class NetworkWatch {
    private(set) var isOnline = true
    /// Called when the network comes back after being away.
    @ObservationIgnored var onReturn: (() -> Void)?
    @ObservationIgnored private var monitor: NWPathMonitor?

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] (path: NWPath) in
            let online: Bool = path.status == .satisfied
            Task { @MainActor in self?.update(online: online) }
        }
        monitor.start(queue: DispatchQueue(label: "MomentsPhone.network"))
        self.monitor = monitor
    }

    private func update(online: Bool) {
        let returned: Bool = online && !isOnline
        isOnline = online
        if returned { onReturn?() }
    }
}
