import CoreTransferable
import MomentsCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "Send Diagnostics…" on the iPhone: shows the whole report first, and sends
/// exactly that text when the person presses Send. Builds without the relay's
/// address (tests, CI, unsigned builds) offer only "Save as File…" via the
/// system share sheet.
struct PhoneSendDiagnosticsSheet: View {
    /// Taken once when the sheet opens, so what is shown is what is sent.
    let report: DiagnosticsReport
    /// `true` when pushed inside `SettingsPage`'s `NavigationStack`; `false`
    /// when presented as a standalone sheet (e.g. from the store-failure view).
    var isPushed: Bool = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var state: SendState = .preview
    @State private var standalonePath: [Int] = []
    @State private var copiedNumber = false
    @State private var copiedResetTask: Task<Void, Never>?

    enum SendState: Equatable {
        case preview
        case sending
        case sent(String)
        case failed(DiagnosticsUpload.Failure)
    }

    var body: some View {
        if isPushed {
            diagnosticsContent
        } else {
            PhoneNavigationSheet(path: $standalonePath) {
                diagnosticsContent
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(role: .close) {
                                dismiss()
                            }
                            .accessibilityIdentifier("diagnostics.close")
                        }
                    }
            } destination: { (_: Int) in
                EmptyView()
            }
            .phoneSheetFillsScreen()
        }
    }

    private var diagnosticsContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch state {
                case .sent(let number):
                    sentView(number)
                case .failed(let failure):
                    explanationText
                    PaperStatus(.problem, failureText(failure))
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("diagnostics.send-failed")
                    reportPreview
                    previewActions
                case .preview, .sending:
                    explanationText
                    reportPreview
                    previewActions
                }
            }
            .padding(.horizontal, PhoneMetrics.screenInset)
            .padding(.top, 12)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Paper.raised.ignoresSafeArea())
        .navigationTitle("Send Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diagnostics.send-sheet")
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
    }

    private var explanationText: some View {
        Text("This is everything that will be sent, to help find sync problems. No photos, memories, places, faces, names or file paths.")
            .font(.footnote)
            .foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    private var reportPreview: some View {
        let shape = RoundedRectangle(cornerRadius: PhoneRadius.field, style: .continuous)
        return ScrollView {
            Text(verbatim: report.text)
                .font(.caption.monospaced())
                .foregroundStyle(Paper.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(14)
        }
        .frame(minHeight: 220, maxHeight: 340)
        .background(Paper.well, in: shape)
        .clipShape(shape)
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: report.text))
        .accessibilityIdentifier("diagnostics.preview")
    }

    @ViewBuilder
    private var previewActions: some View {
        VStack(spacing: 10) {
            if let endpoint = Self.endpoint {
                PhoneActionButton(sendTitle, kind: .prominent, size: .large) {
                    send(to: endpoint)
                }
                .disabled(state == .sending)
                .opacity(state == .sending ? 0.6 : 1)
                .accessibilityIdentifier("diagnostics.send")
            }

            ShareLink(
                item: PhoneDiagnosticsDocument(text: report.text),
                preview: SharePreview(String(localized: "Moments Diagnostics"))
            ) {
                Text("Save as File…")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Paper.accent)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(state == .sending)
            .accessibilityIdentifier("diagnostics.save-file")
        }
    }

    private func sentView(_ number: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(PaperType.hero)
                .foregroundStyle(Paper.positive)
                .accessibilityHidden(true)

            Text("Sent")
                .font(PaperType.title)
                .foregroundStyle(Paper.ink)

            Text(verbatim: number)
                .font(.body.monospaced().weight(.semibold))
                .foregroundStyle(Paper.ink)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    Paper.well,
                    in: RoundedRectangle(cornerRadius: PhoneRadius.thumbnail, style: .continuous)
                )
                .accessibilityIdentifier("diagnostics.reference")

            Text("If needed, pass this number on so these diagnostics can be found.")
                .font(.callout)
                .foregroundStyle(Paper.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                if copiedNumber {
                    PaperStatus(.done, String(localized: "Copied", table: "Settings"))
                        .font(.callout.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: PhoneMetrics.control)
                        .accessibilityIdentifier("diagnostics.copy-number")
                } else {
                    PhoneActionButton("Copy Number", kind: .plain, size: .large) {
                        copyReferenceNumber(number)
                    }
                    .accessibilityIdentifier("diagnostics.copy-number")
                }

                PhoneActionButton("OK", kind: .prominent, size: .large) {
                    dismiss()
                }
                .accessibilityIdentifier("diagnostics.done")
            }
            .padding(.top, 10)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }

    private func copyReferenceNumber(_ number: String) {
        UIPasteboard.general.string = number
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            copiedNumber = true
        }
        UIAccessibility.post(
            notification: .announcement,
            argument: String(localized: "Number copied", table: "Settings")
        )
        copiedResetTask?.cancel()
        copiedResetTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                copiedNumber = false
            }
        }
    }

    private var sendTitle: String {
        switch state {
        case .sending: String(localized: "Sending…")
        case .failed: String(localized: "Retry")
        default: String(localized: "Send")
        }
    }

    private func send(to endpoint: URL) {
        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
            state = .sending
        }
        let osVersion: String = Self.operatingSystemVersionText
        let details: DiagnosticsUpload.Details = PhoneSettingsRule.uploadDetails(for: report, osVersion: osVersion)
        let request: URLRequest = DiagnosticsUpload.request(to: endpoint, report: report.text, details: details)
        Task {
            let result: Result<String, DiagnosticsUpload.Failure> = await DiagnosticsUpload.send(request)
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                switch result {
                case .success(let number):
                    MomentsLog.notice(.app, "diagnostics-sent")
                    state = .sent(number)
                case .failure(let failure):
                    MomentsLog.notice(.app, "diagnostics-send-failed")
                    state = .failed(failure)
                }
            }
        }
    }

    private func failureText(_ failure: DiagnosticsUpload.Failure) -> String {
        switch failure {
        case .offline:
            String(localized: "Not sent: no connection. Try again later, or save it as a file and send that instead.")
        case .tooMany:
            String(localized: "Not sent: too many in the last hour. Try again later, or save it as a file.")
        case .server:
            String(localized: "Not sent: the service didn't accept it. Try again later, or save it as a file.")
        }
    }

    /// The relay's address from Info.plist (set from the gitignored
    /// Local.xcconfig); nil in builds without one.
    static var endpoint: URL? {
        if AppIdentityMigration.isTestProcess {
            return DiagnosticsUpload.endpoint(host: UserDefaults.standard.string(forKey: "MomentsFeedbackHostForTesting"))
        }
        return DiagnosticsUpload.endpoint(host: Bundle.main.object(forInfoDictionaryKey: DiagnosticsUpload.hostInfoKey) as? String)
    }

    private static var operatingSystemVersionText: String {
        let version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
}

/// Plain-text diagnostics report for the iOS share sheet ("Save as File…").
struct PhoneDiagnosticsDocument: Transferable, Sendable {
    let text: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { (document: PhoneDiagnosticsDocument) in
            Data(document.text.utf8)
        }
        .suggestedFileName("Moments Diagnostics.txt")
    }
}

/// Builds a privacy-safe `DiagnosticsReport` from the iPhone environment's
/// status, shelf counts, bundle info and log journal (never touching the
/// store or CloudKit).
enum PhoneDiagnosticsReportBuilder {
    @MainActor
    static func build(
        facts: SyncStatusFacts,
        cards: [ChapterCard],
        isOwner: Bool = false,
        lastSync: Date? = nil,
        isSyncing: Bool = false,
        lastSyncError: String? = nil,
        lastSharingError: String? = nil,
        ownSync: SyncDiagnostics.OwnZone? = nil,
        journal: DiagnosticsJournal = MomentsLog.journal,
        now: Date = .now
    ) -> DiagnosticsReport {
        let photoCount: Int = cards.reduce(0) { (sum: Int, card: ChapterCard) in sum + card.photoCount }
        let videoCount: Int = cards.reduce(0) { (sum: Int, card: ChapterCard) in sum + card.videoCount }
        let memoryCount: Int = cards.reduce(0) { (sum: Int, card: ChapterCard) in sum + card.ownMemoryCount + card.partnerMemoryCount }
        let counts: [(name: StaticString, value: Int)] = [
            ("chapters", cards.count),
            ("photos", photoCount),
            ("videos", videoCount),
            ("memories", memoryCount),
        ]
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let sync: SyncDiagnostics = PhoneSettingsRule.syncDiagnostics(
            facts: facts,
            sharedChapterCount: cards.filter(\.isShared).count,
            isOwner: isOwner,
            lastSync: lastSync,
            isSyncing: isSyncing,
            lastSyncError: lastSyncError,
            lastSharingError: lastSharingError,
            ownSync: ownSync
        )
        return DiagnosticsReport(
            appVersion: PhoneAppVersion.marketing,
            buildNumber: PhoneAppVersion.build,
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            systemName: "iOS",
            architecture: architecture,
            language: Bundle.main.preferredLocalizations.first,
            createdAt: now,
            sync: sync,
            counts: counts,
            events: journal.recent
        )
    }
}

/// Marketing version and build number from the main bundle.
enum PhoneAppVersion {
    static var marketing: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
    }

    static var build: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "0"
    }
}
