// high-risk: sharing: ends the sharing of a chapter that is no longer in the library, once the owner says so
import MomentsCore
import SwiftUI

/// On the Chapters page of both apps: a chapter friends are in is gone from
/// the library, though nobody deleted it here. Nothing ends by itself; the
/// owner is asked, once per chapter. Settings keeps showing it.
struct OwnerChapterMissingQuestion: ViewModifier {
    @Environment(\.chapterFriends) private var friends
    @State private var steps = OwnerChapterSteps()
    @State private var asked: FriendChapter?
    /// Answered here, so not asked again while this page lives.
    @State private var answered: Set<FriendChapter.ID> = []
    @State private var hadFriends = false

    /// The one to ask about now: nothing else of this is on the screen.
    private var next: FriendChapter? {
        guard asked == nil, !steps.isActing, steps.problem == nil else { return nil }
        return friends?.missingChapters.first { !answered.contains($0.id) && !OwnerChapterKept.ids.contains($0.id) }
    }

    func body(content: Content) -> some View {
        content
            .task(id: next?.id) {
                // An alert before this one has to be gone first.
                try? await Task.sleep(for: .milliseconds(600))
                if !Task.isCancelled, let next { asked = next }
            }
            .onChange(of: friends?.missingChapters.map(\.id) ?? []) { (_: [String], missing: [String]) -> Void in
                // Back again, or ended on another device.
                if let asked, !missing.contains(asked.id) { self.asked = nil }
            }
            .alert(
                asked.map { String(localized: "“\($0.name)” is no longer among your chapters", table: "ChapterFriends") } ?? "",
                isPresented: Binding<Bool>(get: { asked != nil }, set: { (shown: Bool) -> Void in if !shown { asked = nil } }),
                presenting: asked
            ) { (chapter: FriendChapter) in
                Button(String(localized: "Stop sharing"), role: .destructive) { stop(chapter) }
                Button(String(localized: "Keep sharing", table: "ChapterFriends"), role: .cancel) {
                    answered.insert(chapter.id)
                    OwnerChapterKept.add(chapter.id)
                }
            } message: { (_: FriendChapter) in
                Text(String(localized: "Friends in it can still see it. If you stop sharing, it disappears from everyone's devices, and what your friends wrote is deleted for good.", table: "ChapterFriends"))
            }
            .alert(
                steps.problem.map { OwnerChapterText.problem($0, hasFriends: hadFriends).what } ?? "",
                isPresented: Binding<Bool>(get: { steps.problem != nil }, set: { (shown: Bool) -> Void in if !shown { steps.forgetProblem() } }),
                presenting: steps.problem
            ) { (_: OwnerChapterSteps.Problem) in
                Button(String(localized: "OK"), role: .cancel) {}
            } message: { (problem: OwnerChapterSteps.Problem) in
                Text(OwnerChapterText.problem(problem, hasFriends: hadFriends).why)
            }
    }

    private func stop(_ chapter: FriendChapter) {
        guard let friends else { return }
        answered.insert(chapter.id)
        hadFriends = !chapter.friendsInside.isEmpty
        Task { _ = await steps.end(chapter.id, with: friends) }
    }
}

/// The missing chapters the owner chose to keep sharing, on this device.
@MainActor
private enum OwnerChapterKept {
    private static let key = "chapterFriends.keptWhileMissing"
    /// UI tests start afresh each time.
    private static let isStored: Bool = !ProcessInfo.processInfo.arguments.contains("-MomentsUITesting")
    static private(set) var ids: Set<String> = isStored ? Set(UserDefaults.standard.stringArray(forKey: key) ?? []) : []

    static func add(_ id: FriendChapter.ID) {
        ids.insert(id)
        if isStored { UserDefaults.standard.set(ids.sorted(), forKey: key) }
    }
}
