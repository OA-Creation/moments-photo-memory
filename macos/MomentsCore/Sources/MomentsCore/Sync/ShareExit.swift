// high-risk: sharing: the order of leaving or ending a share: iCloud first, then this Mac's sync state
import Foundation

/// Leaving the other person's share, or ending one's own: iCloud first, then
/// this device. Until iCloud has taken the step, this device keeps syncing
/// as before, with its queue and how far it got untouched; only then does it
/// forget them. With no connection nothing changes anywhere, and the person
/// is told they need one. (Leaving used to stop syncing and drop the queue
/// first: offline, a stop was left half done, and changes not yet sent were
/// lost. Whole-app review item 9.)
///
/// Leaving can send what is queued first. If that leaves changes unsent,
/// the person stays in the share: they asked for those changes to go.
public enum ShareExit {
    /// What iCloud answered to leaving or ending the share.
    public enum Answer: Equatable, Sendable {
        /// Done, or done already: the share or its zone is gone.
        case done
        /// No connection: nothing changed.
        case offline
        /// Refused for another reason: nothing changed.
        case refused
    }

    /// What one small request to iCloud says, when sending first left
    /// changes unsent.
    public enum Reach: Equatable, Sendable {
        /// iCloud answered: the changes not sent are what to tell.
        case online
        /// No connection.
        case offline
        /// iCloud refused the request (signed out, no permission): that is
        /// what to tell.
        case refused
    }

    /// Why the person is still in the share.
    public enum Reason: Equatable, Sendable {
        case offline
        case refused
        /// Sending first left this many changes unsent (iCloud full or busy).
        case unsent(Int)
    }

    public enum Outcome: Equatable, Sendable {
        /// Out of the share; this device forgot what it kept for it.
        case done
        /// Still in the share, syncing as before.
        case stayed(Reason)
    }

    /// What the device does at each step.
    public struct Steps {
        /// Sends what is queued and waits for it; returns how many changes
        /// are still unsent.
        public var sendQueued: () async -> Int
        /// Whether iCloud can be reached now, and takes requests.
        public var reach: () async -> Reach
        /// Stops syncing, keeping the queue and how far it got.
        public var stopSyncing: () async -> Void
        /// Asks iCloud to leave or end the share.
        public var askServer: () async -> Answer
        /// Syncs again from where it stopped.
        public var resumeSyncing: () async -> Void
        /// Forgets the share on this device.
        public var forget: () async -> Void

        public init(
            sendQueued: @escaping () async -> Int = { 0 },
            reach: @escaping () async -> Reach = { .online },
            stopSyncing: @escaping () async -> Void,
            askServer: @escaping () async -> Answer,
            resumeSyncing: @escaping () async -> Void,
            forget: @escaping () async -> Void
        ) {
            self.sendQueued = sendQueued
            self.reach = reach
            self.stopSyncing = stopSyncing
            self.askServer = askServer
            self.resumeSyncing = resumeSyncing
            self.forget = forget
        }
    }

    /// Takes the steps in their order, on the caller's actor. Syncing stops
    /// before iCloud is asked, so nothing is sent while the share goes (the
    /// owner's engine would make a deleted zone again).
    public static func run(
        sendingFirst: Bool,
        _ steps: Steps,
        isolation: isolated (any Actor)? = #isolation
    ) async -> Outcome {
        if sendingFirst {
            let unsent = await steps.sendQueued()
            if unsent > 0 {
                switch await steps.reach() {
                case .online: return .stayed(.unsent(unsent))
                case .offline: return .stayed(.offline)
                case .refused: return .stayed(.refused)
                }
            }
        }
        await steps.stopSyncing()
        let answer = await steps.askServer()
        guard answer == .done else {
            await steps.resumeSyncing()
            return .stayed(answer == .offline ? .offline : .refused)
        }
        await steps.forget()
        return .done
    }
}
