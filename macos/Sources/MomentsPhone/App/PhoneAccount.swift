import CloudKit
import CryptoKit
import Foundation

/// Which iCloud account is signed in on this phone, as an opaque mark (a
/// hash of the account's CloudKit user, never a name or an address), so the
/// library can tell whose it is before it opens (`PhoneLibrary`).
enum PhoneAccount {
    enum Check: Equatable, Sendable {
        /// This build has no iCloud container (unsigned test builds, CI).
        case noICloudInThisBuild
        case signedOut
        case signedIn(String)
        /// iCloud did not answer in time, or could not say.
        case unknown
    }

    /// The account last seen signed in, kept across launches. When it is
    /// not the library's, the first screen waits longer for iCloud
    /// (`LibraryOwnership.waitsLonger`); it never decides the owner itself.
    static let lastSeenKey = "MomentsPhone.lastSeenAccount"

    static func lastSeen(in defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: lastSeenKey)
    }

    /// Asks iCloud who is signed in, and remembers a signed-in answer as
    /// the last account seen. Never times out by itself: see `first(of:within:)`.
    @MainActor
    static func lookUp(defaults: UserDefaults = .standard) async -> Check {
        guard let identifier = SharingController.configuredContainerIdentifier else { return .noICloudInThisBuild }
        let check: Check = await ask(identifier)
        if case .signedIn(let mark) = check { defaults.set(mark, forKey: lastSeenKey) }
        return check
    }

    /// The lookup's answer if it comes within `timeout`, else `.unknown`;
    /// the lookup goes on, so a late answer can still be awaited.
    static func first(of lookup: Task<Check, Never>, within timeout: Duration) async -> Check {
        let answer = FirstAnswer<Check>()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Check, Never>) in
            answer.wait(with: continuation)
            Task { answer.give(await lookup.value) }
            Task {
                try? await Task.sleep(for: timeout)
                answer.give(.unknown)
            }
        }
    }

    private static func ask(_ identifier: String) async -> Check {
        let container = CKContainer(identifier: identifier)
        do {
            switch try await container.accountStatus() {
            case .available:
                return .signedIn(mark(of: try await container.userRecordID().recordName))
            case .noAccount:
                return .signedOut
            default:
                return .unknown
            }
        } catch {
            return .unknown
        }
    }

    /// The mark of a CloudKit user: the first 16 bytes of its SHA-256.
    static func mark(of recordName: String) -> String {
        SHA256.hash(data: Data(recordName.utf8)).prefix(16).map { (byte: UInt8) -> String in String(format: "%02x", byte) }.joined()
    }
}

/// Hands the first of several answers to one waiting caller.
private final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var early: Value?

    func wait(with continuation: CheckedContinuation<Value, Never>) {
        lock.lock()
        if let early {
            lock.unlock()
            continuation.resume(returning: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func give(_ value: Value) {
        lock.lock()
        guard let continuation else {
            if early == nil { early = value }
            lock.unlock()
            return
        }
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: value)
    }
}
