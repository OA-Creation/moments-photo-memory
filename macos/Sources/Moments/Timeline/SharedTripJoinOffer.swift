import SwiftUI

/// On a trip the other person shared, this person's own photos of the same
/// days, and one click to add them. "No thanks" stops offering these photos.
/// The same row offers a chapter the person touched the photos an import
/// brought of the same trip (review item 16), with its own words.
struct SharedTripJoinOffer: View {
    let tripID: String
    let text: String
    /// Where the row's identifiers start: `<identifier>.<trip id>`, and
    /// `.add.` and `.decline.` for its buttons.
    let identifier: String
    let onJoin: () -> Void
    let onDecline: () -> Void

    init(tripID: String, text: String, identifier: String, onJoin: @escaping () -> Void, onDecline: @escaping () -> Void) {
        self.tripID = tripID
        self.text = text
        self.identifier = identifier
        self.onJoin = onJoin
        self.onDecline = onDecline
    }

    /// The other person's trip: "You took 12 photos these days too".
    init(tripID: String, count: Int, onJoin: @escaping () -> Void, onDecline: @escaping () -> Void) {
        self.init(
            tripID: tripID,
            text: String(localized: "You took \(count) photos these days too"),
            identifier: "trips.join",
            onJoin: onJoin,
            onDecline: onDecline
        )
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle.angled")
                .foregroundStyle(Paper.accent)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button(String(localized: "Move them here"), action: onJoin)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityIdentifier("\(identifier).add.\(tripID)")
            Button(String(localized: "No thanks"), action: onDecline)
                .controlSize(.small)
                .accessibilityIdentifier("\(identifier).decline.\(tripID)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(identifier).\(tripID)")
    }
}
