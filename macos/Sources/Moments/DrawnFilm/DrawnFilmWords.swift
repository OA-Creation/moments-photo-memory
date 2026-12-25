// not-high-risk: the words the film pages show; keeps and sends nothing
import Foundation
import MomentsCore

/// The words of the film pages, the same on the Mac and the iPhone.
enum DrawnFilmWords {
    static func askTitle(_ chapter: String) -> String {
        String(localized: "Turn “\(chapter)” into a film", table: "Review")
    }

    struct Row: Identifiable {
        let label: String
        let text: String
        var id: String { label }
    }

    struct Style: Identifiable {
        let id: String
        let name: String
    }

    /// The four lines before "Start Drawing": what goes out, what never does,
    /// how long it takes and who pays.
    static func askRows(_ offer: DrawnFilmOffer) -> [Row] {
        let photos = String(localized: "\(offer.photos) scaled-down photos", table: "Review")
        let memories = String(localized: "\(offer.memories) memories")
        var later: [String] = [String(localized: "If you change the film later, the words you type for it are sent too.", table: "Review")]
        if DrawnFilmDrawing.showsStills {
            later.insert(String(localized: "Once it is drawn, stills of the film go to the AI for a check, with blank spots where your photos are.", table: "Review"), at: 0)
        }
        return [
            Row(label: String(localized: "Sent to the AI", table: "Review"),
                text: String(localized: "\(photos), \(memories), the chapter's name, dates, rough places and who is in the photos", table: "Review")
                    + "\n" + later.joined(separator: "\n")),
            Row(label: String(localized: "Never sent", table: "Review"),
                text: String(localized: "Originals, videos, exact locations", table: "Review")),
            Row(label: String(localized: "How long", table: "Review"),
                text: String(localized: "About \(offer.minutes.lowerBound) to \(offer.minutes.upperBound) minutes; watch while it is drawn", table: "Review")),
            Row(label: String(localized: "Cost", table: "Review"), text: cost(offer.dollars)),
        ]
    }

    private static func cost(_ dollars: ClosedRange<Double>?) -> String {
        guard let dollars else {
            return String(localized: "Charged to your AI account", table: "Review")
        }
        let low: String = dollars.lowerBound.formatted(.number.precision(.fractionLength(0...1)))
        let high: String = dollars.upperBound.formatted(.number.precision(.fractionLength(0...1)))
        return String(localized: "Estimated $\(low) to $\(high), charged to your AI account", table: "Review")
    }

    /// Why a film cannot be started yet; nil when it can.
    static func obstacle(_ readiness: DrawnFilmOffer.Readiness) -> (title: String, text: String)? {
        switch readiness {
        case .ready:
            nil
        case .noAI:
            (String(localized: "Connect an AI once", table: "Review"),
             String(localized: "Your own AI draws the film. Once one is connected in Settings › AI, you won't see this step again.", table: "Review"))
        case .blindModel(let model):
            (String(localized: "This AI can't look at photos", table: "Review"),
             String(localized: "“\(model)” only reads words. Choose a model in Settings › AI that can also look at photos.", table: "Review"))
        case .nothingToDraw:
            (String(localized: "No photos to draw from yet", table: "Review"),
             String(localized: "Once this chapter has photos, it can become a film.", table: "Review"))
        case .onlyTheirs:
            (String(localized: "Only your partner's photos are here", table: "Review"),
             String(localized: "A film uses them only while it is certain that this chapter is shared.", table: "Review"))
        case .picturesAway:
            (String(localized: "Couldn't get the photos", table: "Review"),
             String(localized: "Check your internet connection and that Moments is allowed to see Apple Photos, then open this page again.", table: "Review"))
        case .unreadable:
            (String(localized: "Couldn't read this chapter", table: "Review"),
             String(localized: "Open this page again in a moment.", table: "Review"))
        }
    }

    static func line(_ line: DrawnFilmScreen.Line) -> String {
        switch line {
        case .thinking:
            String(localized: "The AI is reading what you wrote and thinking up a story", table: "Review")
        case .drawing(let ready):
            String(localized: "Watch while it is drawn: \(ready) parts are ready", table: "Review")
        case .redrawing(nil):
            String(localized: "Finding the parts you mean", table: "Review")
        case .redrawing(let count?):
            String(localized: "Redrawing \(count) parts; the rest stays as it is", table: "Review")
        case .stopped(let reason):
            stopped(reason)
        case .done:
            String(localized: "The film is ready and stays here.", table: "Review")
        }
    }

    /// The system notification when nobody is looking. The chapter is not
    /// named: a locked screen shows it to everybody. Nil when there is nothing to tell.
    static func notification(_ phase: DrawnFilmStatus.Phase) -> (title: String, body: String)? {
        switch phase {
        case .done:
            (String(localized: "Your film is ready", table: "Review"), String(localized: "Open Moments to watch it.", table: "Review"))
        case .stopped(.byPerson), .stopped(.interrupted), .none, .thinking, .drawing, .revising:
            nil
        case .stopped(let reason):
            (String(localized: "Your film stopped halfway", table: "Review"), stopped(reason))
        }
    }

    private static func stopped(_ reason: DrawnFilmStop) -> String {
        switch reason {
        case .offline: String(localized: "No internet connection. What is drawn is kept.", table: "Review")
        case .interrupted: String(localized: "Drawing paused while you were away. What is drawn is kept.", table: "Review")
        case .byPerson: String(localized: "Stopped. What is drawn is kept.", table: "Review")
        case .refused: String(localized: "The AI didn't want to draw this. Try again, or choose another model in Settings › AI.", table: "Review")
        case .outOfCredit: String(localized: "Your AI account has no credit left. Top it up, then go on drawing.", table: "Review")
        case .badKey: String(localized: "The AI key no longer works. Enter it again in Settings › AI.", table: "Review")
        case .noAI: String(localized: "Connect an AI once", table: "Review")
        case .blindModel: String(localized: "This AI can't look at photos. Choose another model in Settings › AI.", table: "Review")
        case .busy: String(localized: "The AI service is busy right now. Go on in a little while.", table: "Review")
        case .allowance: String(localized: "Paused so it doesn't cost more than expected. What is drawn is kept; going on costs extra.", table: "Review")
        case .badDrawing: String(localized: "One part didn't come out right. What is drawn is kept.", table: "Review")
        case .unknown: String(localized: "Drawing stopped halfway. What is drawn is kept.", table: "Review")
        }
    }

    /// The looks that can be drawn on this device so far.
    static let styles: [Style] = DrawnFilm.styles.compactMap { (id: String) -> Style? in
        switch id {
        case "flat": Style(id: id, name: String(localized: "Storybook", table: "Review"))
        case "paper": Style(id: id, name: String(localized: "Cut paper", table: "Review"))
        case "pixel": Style(id: id, name: String(localized: "Pixels", table: "Review"))
        case "chalk": Style(id: id, name: String(localized: "Chalk", table: "Review"))
        default: nil
        }
    }

    /// Up to four things the two people wrote in the chapter, shown while the
    /// AI reads them, so only what may be sent (`DrawnFilmPacket`): nothing
    /// still sealed from either side, and the partner's words only while the
    /// chapter is certainly shared.
    static func quotes(from chapter: TimelineTrip, isShared: Bool) -> [String] {
        var quotes: [String] = []
        for photo in chapter.orderedItems where quotes.count < 4 {
            // As the packet does it: an empty memory does not count as having written.
            let written = photo.memories.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let isSealed: Bool = written.contains(where: \.isSealedUntilBothWritten) && Set(written.map(\.isOwn)).count < 2
            if isSealed { continue }
            for memory in photo.unmaskedMemories() where quotes.count < 4 && (isShared || memory.isOwn) {
                let words: String = memory.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !words.isEmpty { quotes.append(words) }
            }
        }
        return quotes
    }

    /// The save button, which also says how the saving goes.
    static func save(_ saving: DrawnFilmPage.Saving) -> String {
        switch saving {
        case .idle, .failed: String(localized: "Save as Video", table: "Review")
        case .working: String(localized: "Saving", table: "Review")
        case .saved: String(localized: "Saved", table: "Review")
        }
    }

    static func clock(_ seconds: Double) -> String {
        Duration.seconds(max(0, seconds.rounded(.down))).formatted(.time(pattern: .minuteSecond))
    }
}
