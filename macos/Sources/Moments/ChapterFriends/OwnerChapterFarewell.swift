import MomentsCore
import SwiftUI

/// Before a chapter that is shared with friends leaves the library (deleted,
/// merged into another, turned into daily life): asks once, stops the sharing, and only then goes on. When the
/// sharing could not be stopped, the chapter stays.
struct OwnerChapterFarewell: ViewModifier {
    enum Way { case delete, merge, other }

    struct Request {
        let chapter: FriendChapter
        let way: Way
        let goOn: () -> Void
    }

    @Binding var request: Request?
    let steps: OwnerChapterSteps
    let friends: (any ChapterFriends)?

    /// Nil when nobody has to be asked: not shared, or ending already.
    static func request(for chapterID: String, _ way: Way, friends: (any ChapterFriends)?, goOn: @escaping () -> Void) -> Request? {
        guard let friends, friends.isShared(chapterID: chapterID), let chapter = friends.sharedChapter(of: chapterID) else { return nil }
        return Request(chapter: chapter, way: way, goOn: goOn)
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if steps.isActing {
                    WaitingLine().padding(12).background(Paper.canvas, in: Capsule()).padding(.bottom, 20)
                }
            }
            .confirmationDialog(
                request.map { OwnerChapterText.stopTitle($0.chapter) } ?? "",
                isPresented: Binding<Bool>(get: { request != nil }, set: { (shown: Bool) -> Void in if !shown { request = nil } }),
                titleVisibility: .visible, presenting: request
            ) { (asked: Request) in
                Button(answer(asked.way), role: .destructive) { stop(asked) }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: { (_: Request) in
                Text(OwnerChapterText.stopMessage)
            }
            .alert(
                String(localized: "The chapter stays as it is.", table: "ChapterFriends"),
                isPresented: Binding<Bool>(get: { steps.problem != nil }, set: { (shown: Bool) -> Void in if !shown { steps.forgetProblem() } }),
                presenting: steps.problem
            ) { (_: OwnerChapterSteps.Problem) in
                Button(String(localized: "OK"), role: .cancel) {}
            } message: { (problem: OwnerChapterSteps.Problem) in
                Text(OwnerChapterText.problem(problem, hasFriends: true).why)
            }
    }

    private func answer(_ way: Way) -> String {
        switch way {
        case .delete: String(localized: "Stop sharing and delete", table: "ChapterFriends")
        case .merge: String(localized: "Stop sharing and merge", table: "ChapterFriends")
        case .other: String(localized: "Stop sharing and go on", table: "ChapterFriends")
        }
    }

    private func stop(_ asked: Request) {
        guard let friends else { return }
        Task {
            if await steps.end(asked.chapter.id, with: friends) { asked.goOn() }
        }
    }
}
