import MomentsCore
import SwiftUI

/// Under a memory the AI couldn't organize: why, in a few words, and the
/// way to Settings › AI (12-05 review, item 5). One memory says it for each
/// reason; the words wait and are organized once the trouble passes.
/// Nothing shows while AI is off.
struct AINotOrganizedLine: View {
    @Environment(PhotoNoteService.self) private var service
    let item: MediaItem

    var body: some View {
        // Read for every photo in the grid; the rest only where a line shows.
        if let failure = service.reminder(for: item) {
            AINotOrganizedReason(item: item, failure: failure)
        }
    }
}

private struct AINotOrganizedReason: View {
    @Environment(PhotoNoteService.self) private var service
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openSettings) private var openSettings
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var aiEnabled = true
    @AppStorage(AISettings.engineKey, store: AISettings.store) private var aiEngineRaw = AISettings.defaultEngine.rawValue
    @AppStorage(AISettings.baseURLKey, store: AISettings.store) private var aiBaseURL = ""
    @AppStorage(AISettings.providerIDKey, store: AISettings.store) private var aiProviderID = ""
    @AppStorage(AISettings.presetIDKey, store: AISettings.store) private var aiPresetID = ""
    let item: MediaItem
    let failure: AIFailure

    private var requiresManualTrigger: Bool {
        AISettings.requiresManualTrigger(
            engineRaw: aiEngineRaw,
            providerID: aiProviderID,
            presetID: aiPresetID,
            baseURL: aiBaseURL
        )
    }

    var body: some View {
        if aiEnabled {
            // On one line when it fits, the actions below when not.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    status(lines: 1)
                    actions
                }
                VStack(alignment: .leading, spacing: 2) {
                    status(lines: 2)
                    actions
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("library.ai-line.\(item.id)")
        }
    }

    @ViewBuilder
    private var actions: some View {
        if requiresManualTrigger {
            HStack(spacing: 8) {
                retryButton
                settingsLink
            }
        } else {
            settingsLink
        }
    }

    private func status(lines: Int) -> some View {
        // A clock when Moments carries on by itself, a triangle when the
        // person has to change something (or retry manually on a personal plan).
        PaperStatus(
            failure.fixesItself && !requiresManualTrigger ? .waiting : .problem,
            String(localized: "AI couldn't organize this: \(failure.shortReason)")
        )
        .lineLimit(lines)
    }

    private var retryButton: some View {
        Button(String(localized: "Retry")) {
            _ = service.retry(for: item, context: modelContext)
        }
        .buttonStyle(.link)
        .foregroundStyle(Paper.accent)
        .lineLimit(1)
        .fixedSize()
        .accessibilityIdentifier("library.ai-line.retry.\(item.id)")
    }

    private var settingsLink: some View {
        Button(String(localized: "Go to Settings")) {
            SettingsJump.request(SettingsJump.ai)
            openSettings()
        }
        .buttonStyle(.link)
        .foregroundStyle(Paper.accent)
        .lineLimit(1)
        .fixedSize()
        .accessibilityIdentifier("library.ai-line.settings.\(item.id)")
    }
}

/// Settings › AI's status while nothing is being tested: the last time the
/// AI couldn't organize words, and why. Gone once words get through again
/// or the setup works.
struct LastOrganizeFailureStatus: View {
    @AppStorage(PhotoNoteService.lastFailureKey, store: AISettings.store) private var stored = ""

    var body: some View {
        if let last = LastOrganizeFailure(stored: stored) {
            PaperStatus(
                last.failure.fixesItself ? .waiting : .problem,
                String(localized: "Last time AI couldn't organize: \(last.failure.shortReason) (\(Self.when(last.at)))")
            )
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("settings.ai-last-failure")
        }
    }

    /// "20:34" today, with the day before that.
    static func when(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        date.formatted(date: calendar.isDate(date, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
    }
}

extension AIFailure {
    /// A few words for why, for "AI couldn't organize this: …": the
    /// beginning of `message`, without what to do.
    var shortReason: String {
        switch kind {
        case .notSetUp:
            return String(localized: "not set up yet")
        case .unavailable:
            return String(localized: "not available on this Mac")
        case .badKey:
            return String(localized: "wrong API key")
        case .noBalance:
            return String(localized: "out of credit")
        case .quotaUsedUp:
            return String(localized: "quota used up")
        case .periodQuotaExhausted:
            return String(localized: "plan quota cooling down")
        case .regionNotServed:
            return String(localized: "regional limit")
        case .forbidden:
            return String(localized: "key not allowed to use this model")
        case .modelNotFound:
            return String(localized: "no such model")
        case .addressNotFound:
            return String(localized: "no AI service at this address")
        case .badRequest:
            return String(localized: "request not accepted")
        case .badAnswer:
            return String(localized: "answer not in the form needed")
        case .refused:
            return String(localized: "the model declined")
        case .insecureAddress:
            return String(localized: "needs an https:// address")
        case .cannotConnect:
            return String(localized: "can't reach the address")
        case .offline:
            return String(localized: "this Mac is offline")
        case .timedOut:
            return String(localized: "no answer in time")
        case .rateLimited:
            return String(localized: "too many requests")
        case .serverError:
            return String(localized: "trouble at the service's end")
        case .overloaded:
            return String(localized: "the service is too busy")
        case .other:
            return String(localized: "the model couldn't answer")
        }
    }
}

/// Opens Settings at one of its sections: the section asked for is kept
/// until the page shows it (`SettingsView`), also when Settings is open
/// already.
@MainActor
enum SettingsJump {
    static let ai = "settings.section.ai"
    static let notification = Notification.Name("moments.settings.jump")
    private static var pending: String?

    static func request(_ section: String) {
        pending = section
        NotificationCenter.default.post(name: notification, object: nil)
    }

    /// The section to show, once.
    static func take() -> String? {
        defer { pending = nil }
        return pending
    }
}
