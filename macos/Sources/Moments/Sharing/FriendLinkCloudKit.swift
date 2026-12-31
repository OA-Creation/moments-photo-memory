// high-risk: sharing: asks to join a friend chapter in iCloud
import CloudKit
import Foundation
import MomentsCore
import os

/// The iCloud side of `FriendAsking`. Not used by either app yet.
struct FriendLinkCloudKit: FriendLinkCloud {
    let container: CKContainer

    var canAsk: Bool {
        if #available(macOS 26.0, iOS 26.0, *) { return FriendChapterFlag.isEnabled }
        return false
    }

    func account() async throws -> String {
        do { return try await container.userRecordID().recordName } catch { throw FriendChapterCloudSink.trouble(of: error) }
    }

    func look(at link: FriendChapterLink, account: String) async throws -> (meaning: FriendLinkMeaning, invitation: CKShare.Metadata) {
        let metadata: CKShare.Metadata
        do {
            metadata = try await withCheckedThrowingContinuation { (done: CheckedContinuation<CKShare.Metadata, any Error>) in
                container.fetchShareMetadata(with: link.url) { (metadata: CKShare.Metadata?, error: (any Error)?) in
                    if let metadata { done.resume(returning: metadata) } else {
                        done.resume(throwing: error ?? FriendSendTrouble.other("no answer for the link"))
                    }
                }
            }
        } catch {
            throw error as? FriendSendTrouble ?? FriendChapterCloudSink.trouble(of: error)
        }
        return (Self.meaning(of: metadata, in: container.containerIdentifier, account: account), metadata)
    }

    /// Reads names only as text: to a stranger they are empty, and an empty
    /// name in a CloudKit ID ends the app.
    nonisolated static func meaning(of metadata: CKShare.Metadata, in container: String?, account: String) -> FriendLinkMeaning {
        let zone = metadata.share.recordID.zoneID
        let standing: FriendLinkMeaning.Standing = switch metadata.participantStatus {
        case .pending: .pending
        case .accepted: .accepted
        default: .none
        }
        let told = metadata.containerIdentifier
        return FriendLinkMeaning(
            zoneName: zone.zoneName, ownerName: zone.ownerName, standing: standing,
            isOtherApp: !told.isEmpty && told != container, account: account
        )
    }

    func accept(_ invitation: CKShare.Metadata) async throws {
        // Anything else CloudKit refuses, or ends the app for.
        guard invitation.participantStatus == .pending, !invitation.share.recordID.zoneID.zoneName.isEmpty else {
            throw FriendSendTrouble.other("no invitation")
        }
        do { _ = try await container.accept(invitation) } catch { throw FriendChapterCloudSink.trouble(of: error) }
    }

    /// Measured (12-30): iCloud answers yes also for a chapter that was
    /// stopped. Both the link's own answer and the whole one must be yes.
    func ask(with link: FriendChapterLink) async throws {
        guard FriendChapterFlag.isEnabled, #available(macOS 26.0, iOS 26.0, *) else { throw FriendSendTrouble.other("system") }
        let own = OSAllocatedUnfairLock<FriendAnswer.Record?>(initialState: nil)
        let operation = CKShareRequestAccessOperation(shareURLs: [link.url])
        operation.qualityOfService = .userInitiated
        operation.perShareAccessRequestResultBlock = { (_: URL, result: Result<Void, any Error>) in
            let record: FriendAnswer.Record = switch result {
            case .success: .saved
            case .failure(let error): .refused(FriendChapterCloudSink.trouble(of: error))
            }
            own.withLock { $0 = record }
        }
        let container = container
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            operation.shareAccessRequestResultBlock = { (result: Result<Void, any Error>) in
                switch (own.withLock { $0 }, result) {
                case (.refused(let trouble)?, _): done.resume(throwing: trouble)
                case (_, .failure(let error)): done.resume(throwing: FriendChapterCloudSink.trouble(of: error))
                case (.saved?, .success): done.resume()
                case (nil, .success): done.resume(throwing: FriendSendTrouble.other("no answer for the request"))
                }
            }
            container.add(operation)
        }
    }
}
