// high-risk: privacy: loads the photos a person picked for a chapter with friends, and keeps only their clean copies
import CoreGraphics
import Foundation
import MomentsCore
import Observation
import os
import PhotosUI
import SwiftUI

/// One photo of the selection. It has no name and no ID: the system's picker
/// hands over just the picture, and asks for no access to the library.
struct FriendAddPick: Sendable {
    /// As Apple Photos shows it, with its edits. It may be downloaded from
    /// iCloud, because the person picked it and the page says so.
    let load: @Sendable () async throws -> ChapterPictureCopies.Loaded

    init(load: @escaping @Sendable () async throws -> ChapterPictureCopies.Loaded) { self.load = load }

    init(_ item: PhotosPickerItem) {
        load = { () async throws -> ChapterPictureCopies.Loaded in
            ChapterPictureCopies.Loaded(content: .data(try await FriendPickLoading.data(of: item)))
        }
    }
}

/// The clean copies of one opening of "Add photos…", in memory only, until its
/// page closes.
@MainActor
@Observable
final class FriendAddCopies {
    /// For the page: small pictures of the copies, by place in the selection.
    private(set) var small: [Int: CGImage] = [:]
    /// The opening they were made for.
    @ObservationIgnored weak var flow: FriendAddFlow?
    @ObservationIgnored private let picks: [FriendAddPick]
    @ObservationIgnored private let pictures: FriendStepPictures
    @ObservationIgnored private var copies: [Int: ChapterPictureCopies.Copy] = [:]

    init(_ picks: [FriendAddPick], pictures: FriendStepPictures? = nil) {
        self.picks = picks
        self.pictures = pictures ?? .shared
    }

    var tools: FriendAddTools {
        FriendAddTools(
            prepare: { (wanted: [Int], progress: @escaping @MainActor (Int) -> Void) async throws -> [Int: FriendAddTools.Copy] in
                try await self.prepare(wanted, progress: progress)
            },
            lend: { (wanted: [Int], work: ([FriendStep.Photo]) async throws -> FriendPostOutcome) async throws -> FriendPostOutcome in
                let lent = wanted.compactMap { (index: Int) -> (libraryID: String?, copy: ChapterPictureCopies.Copy)? in
                    self.copies[index].map { (libraryID: nil, copy: $0) }
                }
                guard lent.count == wanted.count else { throw FriendNotSent.empty }
                return try await self.pictures.lend(lent, work)
            }
        )
    }

    /// One after the other, so that each shows as soon as it is there and only
    /// one full photo is in memory.
    private func prepare(_ wanted: [Int], progress: @escaping @MainActor (Int) -> Void) async throws -> [Int: FriendAddTools.Copy] {
        copies = [:]
        small = [:]
        let now = Date()
        var made: [Int: FriendAddTools.Copy] = [:]
        for (done, index) in wanted.enumerated() where picks.indices.contains(index) {
            let prepared: ChapterPictureCopies.Prepared = try await ChapterPictureCopies.prepare(
                [picks[index]], load: { (pick: FriendAddPick) async throws -> ChapterPictureCopies.Loaded in try await pick.load() }
            )
            if let copy = prepared.copies.first {
                copies[index] = copy
                small[index] = await Self.small(copy.jpeg)
                made[index] = FriendAddTools.Copy(bytes: copy.jpeg.count, time: FriendStepPictures.time(copy.takenAt, addedAt: now))
            }
            progress(done + 1)
        }
        return made
    }

    private nonisolated static func small(_ jpeg: Data) async -> CGImage? {
        ImageDecoding.propertiesAndThumbnail(from: jpeg, maxPixelSize: 720)?.thumbnail
    }
}

/// Loads one picked photo. A press on "Cancel" ends the wait at once, also
/// when iCloud doesn't answer.
private final class FriendPickLoading: Sendable {
    private struct State {
        var waiting: CheckedContinuation<Data, any Error>?
        var progress: Progress?
        var isOver = false
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    static func data(of item: PhotosPickerItem) async throws -> Data {
        let loading = FriendPickLoading()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Data, any Error>) in
                guard loading.begin(waiting) else { return }
                let progress: Progress = item.loadTransferable(type: Data.self) { (result: Result<Data?, any Error>) in
                    loading.end(result.flatMap { (data: Data?) -> Result<Data, any Error> in
                        data.map { .success($0) } ?? .failure(CocoaError(.fileReadUnknown))
                    })
                }
                loading.follow(progress)
            }
        } onCancel: {
            loading.end(.failure(CancellationError()))
        }
    }

    private func begin(_ waiting: CheckedContinuation<Data, any Error>) -> Bool {
        let begins: Bool = state.withLockUnchecked { (state: inout State) -> Bool in
            if !state.isOver { state.waiting = waiting }
            return !state.isOver
        }
        if !begins { waiting.resume(throwing: CancellationError()) }
        return begins
    }

    private func follow(_ progress: Progress) {
        let isOver: Bool = state.withLockUnchecked { (state: inout State) -> Bool in
            if !state.isOver { state.progress = progress }
            return state.isOver
        }
        if isOver { progress.cancel() }
    }

    /// The first answer counts, and only that one.
    private func end(_ result: Result<Data, any Error>) {
        let before: State = state.withLockUnchecked { (state: inout State) -> State in
            defer { state = State(isOver: true) }
            return state
        }
        if case .failure = result { before.progress?.cancel() }
        before.waiting?.resume(with: result)
    }
}
