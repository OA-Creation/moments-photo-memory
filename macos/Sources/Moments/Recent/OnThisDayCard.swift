import Foundation
import MomentsCore
import SwiftUI

// MARK: - On This Day Quiet Anniversary Card (C-01 Mac Half)

enum OnThisDayEngine {
    static let dismissedDateKey = TodayCardPolicy.storageKey(for: .onThisDay)

    struct Candidate: Sendable {
        let photoID: String
        let dayKey: String
        let year: Int
        let title: String
        let memoryText: String?
        let isOwnMemory: Bool
        let isFavorite: Bool
        let tripID: String?
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let id: String
        let year: Int
        let yearsAgo: Int
        let title: String
        let snippet: String?
        let isOwnMemory: Bool
        let isFavorite: Bool
        let photoID: String
        let tripID: String?
    }

    static func todayKey(now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> String {
        TodayCardPolicy.dayKey(for: now, calendar: calendar)
    }

    static func isDismissedToday(
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) -> Bool {
        defaults.string(forKey: dismissedDateKey) == todayKey(now: now, calendar: calendar)
    }

    static func dismissToday(
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent,
        defaults: any DecisionStore = LibraryDecisions.shared
    ) {
        defaults.set(todayKey(now: now, calendar: calendar), forKey: dismissedDateKey)
    }

    /// Selects at most one highlight per past year (`year < currentYear`, same
    /// month & day) strictly requiring an authored non-empty memory OR favorite.
    static func select(
        candidates: [Candidate],
        currentYear: Int,
        month: Int,
        day: Int,
        limit: Int = 5
    ) -> [Entry] {
        let expectedSuffix = String(format: "-%02d-%02d", month, day)
        var bestByYear: [Int: (score: Int, entry: Entry)] = [:]
        for candidate in candidates {
            guard candidate.year < currentYear,
                  candidate.dayKey.hasSuffix(expectedSuffix) else { continue }
            let trimmed = candidate.memoryText?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasMemory = !(trimmed?.isEmpty ?? true)
            guard hasMemory || candidate.isFavorite else { continue }
            let score = (hasMemory ? 2 : 0) + (candidate.isFavorite ? 1 : 0)
            let entry = Entry(
                id: "\(candidate.year)-\(candidate.photoID)",
                year: candidate.year,
                yearsAgo: currentYear - candidate.year,
                title: candidate.title,
                snippet: hasMemory ? trimmed : nil,
                isOwnMemory: candidate.isOwnMemory,
                isFavorite: candidate.isFavorite,
                photoID: candidate.photoID,
                tripID: candidate.tripID
            )
            if let existing = bestByYear[candidate.year] {
                if score > existing.score || (score == existing.score && entry.photoID < existing.entry.photoID) {
                    bestByYear[candidate.year] = (score, entry)
                }
            } else {
                bestByYear[candidate.year] = (score, entry)
            }
        }
        return bestByYear.values
            .map(\.entry)
            .sorted { $0.year > $1.year }
            .prefix(max(0, limit))
            .map { $0 }
    }
}

struct OnThisDayCard: View {
    let entries: [OnThisDayEngine.Entry]
    let itemByID: [String: MediaItem]
    let onOpenPhoto: (String) -> Void
    let onDismiss: () -> Void
    var accessibilityPrefix: String = "trips.onThisDay"

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(Paper.accent)
                Text(String(localized: "On This Day"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Paper.muted)
                Spacer(minLength: 8)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundStyle(Paper.muted)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Dismiss for today"))
                .accessibilityLabel(String(localized: "Dismiss"))
                .accessibilityIdentifier("\(accessibilityPrefix).dismiss")
            }

            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(entries) { entry in
                        Button {
                            onOpenPhoto(entry.photoID)
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Group {
                                    if let media = itemByID[entry.photoID] {
                                        ThumbnailView(item: media, width: 220, height: 165)
                                    } else {
                                        RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous)
                                            .fill(Paper.well)
                                    }
                                }
                                .frame(width: 96, height: 72)
                                .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
                                .overlay(alignment: .bottomTrailing) {
                                    if entry.isFavorite {
                                        Image(systemName: "heart.fill")
                                            .font(.caption)
                                            .foregroundStyle(.white)
                                            .shadow(color: Paper.shadow.opacity(0.35), radius: 2)
                                            .padding(4)
                                    }
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.yearsAgo == 1
                                         ? String(localized: "1 year ago · \(String(entry.year))")
                                         : String(localized: "\(entry.yearsAgo) years ago · \(String(entry.year))"))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Paper.accent)
                                    if !entry.title.isEmpty {
                                        Text(entry.title)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(Paper.ink)
                                            .lineLimit(1)
                                    }
                                    if let snippet = entry.snippet {
                                        Text(snippet)
                                            .font(PaperType.comment)
                                            .foregroundStyle(Paper.muted)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                .frame(width: 200, alignment: .leading)
                            }
                            .padding(10)
                            .background(Paper.well.opacity(0.6), in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("\(accessibilityPrefix).entry.\(entry.year)")
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: 880, alignment: .leading)
        .background(Paper.raised, in: shape)
        .shadow(color: Paper.shadow.opacity(0.05), radius: 6, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityPrefix)
    }
}
