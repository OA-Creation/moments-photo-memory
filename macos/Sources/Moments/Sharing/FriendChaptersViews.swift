// high-risk: sharing: what the Chapters pages of both apps share about chapters with friends
import CoreGraphics
import Foundation
import MomentsCore
import SwiftUI

/// On the Chapters page: keeps the list at the account that is signed in,
/// reads it, and takes a link the system handed over. With the switch off
/// it does nothing.
struct FriendChaptersFollowing: ViewModifier {
    private let host = FriendChaptersHost.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task(id: host.accountID) {
                host.follow()
                await host.model.refresh()
            }
            .onChange(of: scenePhase) { (_: ScenePhase, now: ScenePhase) in
                guard now == .active, !host.model.isReading else { return }
                Task { await host.model.refresh() }
            }
            .onChange(of: host.canTakeLink, initial: true) { (_: Bool, can: Bool) in
                if can { host.takeLink() }
            }
    }
}

/// The words both apps put together from numbers, dates and answers.
enum FriendWords {
    /// What counts as this year. Made-up chapters have their own today.
    static var now: Date {
        #if DEBUG
        if let today = FriendChaptersDemo.today { return today }
        #endif
        return Date()
    }

    /// "16 photos · 3 people"
    static func counts(_ card: FriendShelfCard) -> String {
        let photos = String(localized: "\(card.photos) photos", table: "Friends")
        let people: String = card.people.count > 1
            ? String(localized: "\(card.people.count) people", table: "Friends")
            : String(localized: "Only you", table: "Friends")
        return photos + " · " + people
    }

    static func asked(_ request: FriendRequestNote) -> String {
        let day: String = request.askedAt.formatted(.dateTime.month(.abbreviated).day())
        return String(localized: "You asked to join a chapter on \(day)", table: "Friends")
    }

    /// - Parameter isUnapproved: they looked, and no yes was there.
    static func afterAsking(isUnapproved: Bool) -> String {
        isUnapproved
            ? String(localized: "No approval seen yet. Moments can’t tell if it was declined. Ask the person who sent the link.", table: "Friends")
            : String(localized: "Moments can’t tell if it was declined. Ask the person who sent the link.", table: "Friends")
    }

    static func notice(_ notice: FriendChaptersModel.JoinNotice) -> (title: String, detail: String?) {
        let copyAgain = String(localized: "Ask your friend to copy it from Moments again.", table: "Friends")
        switch notice {
        case .notALink: return (String(localized: "This isn’t a chapter link", table: "Friends"), copyAgain)
        // Stopped, closed or mistyped: iCloud says the same for all.
        case .leadsNowhere:
            return (String(localized: "This link doesn’t open", table: "Friends"), String(
                localized: "Sharing may have stopped, or part of the link is missing. Ask your friend to copy it from Moments again.", table: "Friends"
            ))
        case .newerVersion:
            return (
                String(localized: "Update Moments first, then join", table: "Friends"),
                String(localized: "This chapter comes from a newer version of Moments.", table: "Friends")
            )
        case .offline: return (String(localized: "No connection"), String(localized: "Check your connection and try again.", table: "Settings"))
        case .failed: return (String(localized: "Try again in a moment."), nil)
        }
    }
}

/// The picture of a chapter's first photo, filling the space it is given.
struct FriendCoverPicture: View {
    let card: FriendShelfCard
    @State private var image: CGImage?
    @State private var shown: FriendPhotoID?

    /// Tried again after each read of the list, until it is there.
    private struct Attempt: Hashable {
        let photo: FriendPhotoID?
        let isReading: Bool
    }

    var body: some View {
        let model: FriendChaptersModel = FriendChaptersHost.shared.model
        Paper.well
            .overlay {
                if let image, shown == card.cover {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        // Also the part that is cut off would take clicks.
                        .allowsHitTesting(false)
                        .transition(.opacity)
                } else if card.cover == nil {
                    Image(systemName: "book.pages")
                        .foregroundStyle(Paper.muted)
                        .accessibilityHidden(true)
                }
            }
            .clipped()
            .task(id: Attempt(photo: card.cover, isReading: model.isReading)) {
                guard let photo = card.cover, shown != photo, let file = await model.picture(of: card) else { return }
                let decoded: CGImage? = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                    ImageDecoding.thumbnail(at: file, maxPixelSize: 1600)
                }.value
                guard !Task.isCancelled, let decoded else { return }
                withAnimation(Motion.fadeIn) {
                    image = decoded
                    shown = photo
                }
            }
    }
}

/// Small faces of whoever is in: the first letter of a name, me last. Where
/// iCloud doesn't tell the name, a small figure.
struct FriendFaces: View {
    let people: [FriendShelfCard.Person]
    let side: CGFloat

    /// As many as a card has room for; its line tells the number.
    private static let limit = 5

    private var shown: [FriendShelfCard.Person] {
        people.count > Self.limit ? Array(people.prefix(Self.limit - 1) + people.suffix(1)) : people
    }

    var body: some View {
        HStack(spacing: -6) {
            ForEach(Array(shown.enumerated()), id: \.offset) { (_: Int, person: FriendShelfCard.Person) in
                FriendFace(person: person, side: side)
                    .padding(1.5)
                    .background(Paper.raised, in: Circle())
            }
        }
        .accessibilityHidden(true)
    }
}

/// One of them.
struct FriendFace: View {
    let person: FriendShelfCard.Person
    let side: CGFloat

    var body: some View {
        Group {
            if letter.isEmpty {
                Image(systemName: "person")
                    .resizable()
                    .scaledToFit()
                    .padding(side * 0.28)
            } else {
                Text(verbatim: letter)
                    .font(.caption.weight(.semibold))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
            }
        }
            .foregroundStyle(person.isMe ? Paper.accent : Paper.muted)
            .frame(width: side, height: side)
            .background(Paper.line, in: Circle())
    }

    private var letter: String {
        let name: String = person.isMe ? String(localized: "Me") : (person.name ?? "")
        return name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? ""
    }
}
