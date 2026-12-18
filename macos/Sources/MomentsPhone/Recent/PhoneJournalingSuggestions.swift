import Foundation
import MomentsCore
import SwiftUI
import UIKit

#if canImport(JournalingSuggestions) && !targetEnvironment(simulator)
import JournalingSuggestions
#endif

/// Runtime availability check for Apple's `JournalingSuggestionsPicker`
/// (Product #24).
///
/// Hides the entry completely on simulators, older iOS releases, non-iPhone
/// idioms, and builds without the `com.apple.developer.journal.allow`
/// entitlement so the writing sheet never crashes or shows a dead button.
enum PhoneJournalingSuggestionsAvailability {
    static let entitlementKey = "com.apple.developer.journal.allow"
    static let requiredEntitlementValue = "suggestions"
    static let signedContainerInfoKey = "MomentsCloudKitContainerIdentifier"

    #if DEBUG
    static let previewLaunchArgument = "-MomentsPhonePreviewJournalSuggestions"

    static var isDebugPreviewRequested: Bool {
        let arguments: [String] = ProcessInfo.processInfo.arguments
        return DemoScenario.requested(in: arguments) != nil
            && arguments.contains(previewLaunchArgument)
    }
    #endif

    @MainActor
    private static var cachedMainBundleAvailability: Bool?

    @MainActor
    static var current: Bool {
        #if DEBUG
        if isDebugPreviewRequested {
            return true
        }
        #endif
        return cachedAvailability {
            isAvailable(bundle: .main, isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone)
        }
    }

    /// Computes and caches the `.main` bundle availability once per process so
    /// SwiftUI body re-evaluations (e.g. on every keystroke) never re-read or
    /// re-parse `embedded.mobileprovision`.
    @MainActor
    static func cachedAvailability(evaluator: () -> Bool) -> Bool {
        if let cached = cachedMainBundleAvailability {
            return cached
        }
        let value: Bool = evaluator()
        cachedMainBundleAvailability = value
        return value
    }

    #if DEBUG
    @MainActor
    static func resetCachedAvailabilityForTesting() {
        cachedMainBundleAvailability = nil
    }
    #endif

    static func isAvailable(bundle: Bundle = .main, isPhoneIdiom: Bool) -> Bool {
        let frameworkAvailable: Bool
        #if canImport(JournalingSuggestions)
        frameworkAvailable = true
        #else
        frameworkAvailable = false
        #endif
        let isSimulator: Bool
        #if targetEnvironment(simulator)
        isSimulator = true
        #else
        isSimulator = false
        #endif
        let osSupported: Bool
        if #available(iOS 17.2, *) { osSupported = true } else { osSupported = false }

        let profileAllows: Bool? = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }
            .map { entitlementAllowsSuggestions(inProvisioningProfileData: $0) }
        let container: String = (bundle.object(forInfoDictionaryKey: signedContainerInfoKey) as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return JournalingSuggestionsAvailabilityRule.isAvailable(
            frameworkAvailable: frameworkAvailable,
            isSimulator: isSimulator,
            osSupported: osSupported,
            isPhoneIdiom: isPhoneIdiom,
            profileAllowsSuggestions: profileAllows,
            hasSignedEntitlementContext: !container.isEmpty
        )
    }

    /// Reads the XML plist embedded in an Apple `.mobileprovision` file and
    /// checks whether `com.apple.developer.journal.allow` permits suggestions.
    static func entitlementAllowsSuggestions(inProvisioningProfileData data: Data) -> Bool {
        guard let plistData = extractPlistData(from: data),
              let raw = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = raw["Entitlements"] as? [String: Any],
              let value = entitlements[entitlementKey]
        else { return false }
        if let allowedValues = value as? [String] { return allowedValues.contains(requiredEntitlementValue) }
        if let allowedFlag = value as? Bool { return allowedFlag }
        return false
    }

    private static func extractPlistData(from data: Data) -> Data? {
        let startRange: Range<Data.Index>? = data.range(of: Data("<?xml".utf8)) ?? data.range(of: Data("<plist".utf8))
        guard let start = startRange?.lowerBound,
              let endRange = data.range(of: Data("</plist>".utf8), in: start..<data.endIndex)
        else { return nil }
        return data.subdata(in: start..<endRange.upperBound)
    }
}

/// Optional, quiet entry in "Write about this day…" that opens Apple's
/// out-of-process `JournalingSuggestionsPicker` (Product #24).
///
/// Only the hints from the single suggestion the user explicitly picks enter
/// the editable draft; nothing is auto-saved, and the entry disappears cleanly
/// whenever the framework or entitlement is unavailable.
struct PhoneJournalingSuggestionsEntry: View {
    let dayDate: Date
    var availabilityOverride: Bool? = nil
    let onApplyPrefill: (JournalingSuggestionPrefill) -> Void

    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @State private var appliedHintSummary: String?

    var body: some View {
        let showsEntry: Bool = availabilityOverride ?? PhoneJournalingSuggestionsAvailability.current
        if showsEntry {
            VStack(alignment: .leading, spacing: 6) {
                pickerControl

                if let summary = appliedHintSummary {
                    let prefix: String = String(localized: "From your suggestion", table: "Recent")
                    Text(verbatim: "\(prefix) · \(summary)")
                        .font(.footnote)
                        .foregroundStyle(Paper.muted)
                        .lineLimit(2)
                        .padding(.horizontal, 6)
                        .accessibilityIdentifier("recent.writeDay.journalHint")
                }
            }
        }
    }

    @ViewBuilder
    private var pickerControl: some View {
        #if canImport(JournalingSuggestions) && !targetEnvironment(simulator)
        if #available(iOS 17.2, *) {
            JournalingSuggestionsPicker {
                entryLabel
            } onCompletion: { (suggestion: JournalingSuggestion) async in
                let input: JournalingSuggestionInput = await Self.extractInput(from: suggestion)
                let prefill: JournalingSuggestionPrefill = JournalingSuggestionDraftBuilder.prefill(
                    from: input,
                    sheetDayDate: dayDate,
                    calendar: calendar,
                    locale: locale
                )
                guard !prefill.isEmpty else { return }
                await MainActor.run {
                    appliedHintSummary = prefill.contextHintSummary
                    onApplyPrefill(prefill)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("recent.writeDay.journalSuggestions")
            .accessibilityHint(String(
                localized: "Choose a place, walk, or song to start your memory. Only what you pick is shared with Moments.",
                table: "Recent"
            ))
        }
        #else
        #if DEBUG
        Button {
            applySyntheticPreviewSuggestion()
        } label: {
            entryLabel
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("recent.writeDay.journalSuggestions")
        .accessibilityHint(String(
            localized: "Choose a place, walk, or song to start your memory. Only what you pick is shared with Moments.",
            table: "Recent"
        ))
        #else
        EmptyView()
        #endif
        #endif
    }

    private var entryLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.subheadline)
                .foregroundStyle(Paper.accent)
                .accessibilityHidden(true)
            Text("Ideas from your iPhone…", tableName: "Recent")
                .font(.subheadline)
                .foregroundStyle(Paper.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: PhoneMetrics.control)
        .background(Paper.well, in: Capsule())
        .contentShape(Capsule())
    }

    #if DEBUG
    private func applySyntheticPreviewSuggestion() {
        let syntheticInput = JournalingSuggestionInput(
            title: "Afternoon walk by the harbor",
            placeName: "Harbor Pier",
            cityName: "Lisbon",
            date: dayDate
        )
        let prefill: JournalingSuggestionPrefill = JournalingSuggestionDraftBuilder.prefill(
            from: syntheticInput,
            sheetDayDate: dayDate,
            calendar: calendar,
            locale: locale
        )
        guard !prefill.isEmpty else { return }
        appliedHintSummary = prefill.contextHintSummary
        onApplyPrefill(prefill)
    }
    #endif

    #if canImport(JournalingSuggestions) && !targetEnvironment(simulator)
    @available(iOS 17.2, *)
    private static func extractInput(from suggestion: JournalingSuggestion) async -> JournalingSuggestionInput {
        let locations: [JournalingSuggestion.Location] = await suggestion.content(forType: JournalingSuggestion.Location.self)
        let locationGroups: [JournalingSuggestion.LocationGroup] = await suggestion.content(forType: JournalingSuggestion.LocationGroup.self)
        let firstLocation: JournalingSuggestion.Location? = locations.first ?? locationGroups.first?.locations.first

        let reflections: [JournalingSuggestion.Reflection] = await suggestion.content(forType: JournalingSuggestion.Reflection.self)
        let songs: [JournalingSuggestion.Song] = await suggestion.content(forType: JournalingSuggestion.Song.self)
        let podcasts: [JournalingSuggestion.Podcast] = await suggestion.content(forType: JournalingSuggestion.Podcast.self)
        let genericMedia: [JournalingSuggestion.GenericMedia] = await suggestion.content(forType: JournalingSuggestion.GenericMedia.self)
        let workouts: [JournalingSuggestion.Workout] = await suggestion.content(forType: JournalingSuggestion.Workout.self)
        let eventPosters: [JournalingSuggestion.EventPoster] = await suggestion.content(forType: JournalingSuggestion.EventPoster.self)

        let firstSong: JournalingSuggestion.Song? = songs.first
        let firstPodcast: JournalingSuggestion.Podcast? = podcasts.first
        let firstGenericMedia: JournalingSuggestion.GenericMedia? = genericMedia.first
        let firstWorkout: JournalingSuggestion.Workout? = workouts.first
        let firstEvent: JournalingSuggestion.EventPoster? = eventPosters.first

        let mediaTitle: String? = firstSong?.song ?? firstPodcast?.episode ?? firstGenericMedia?.title
        let mediaArtist: String? = firstSong?.artist ?? firstPodcast?.show ?? firstGenericMedia?.artist
        let eventTitle: String? = firstEvent.map { String($0.title.characters) }
        let resolvedTitle: String = suggestion.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (eventTitle ?? "")
            : suggestion.title
        let resolvedPlace: String? = firstLocation?.place ?? firstEvent?.placeName
        let resolvedDate: Date? = suggestion.date?.start
            ?? firstLocation?.date
            ?? firstEvent?.eventStart
            ?? firstSong?.date
            ?? firstPodcast?.date
            ?? firstGenericMedia?.date
            ?? firstWorkout?.details?.date?.start

        return JournalingSuggestionInput(
            title: resolvedTitle,
            reflectionPrompt: reflections.first?.prompt,
            placeName: resolvedPlace,
            cityName: firstLocation?.city,
            date: resolvedDate,
            mediaTitle: mediaTitle,
            mediaArtist: mediaArtist,
            workoutName: firstWorkout?.details?.localizedName
        )
    }
    #endif
}
