import AppKit
import MomentsCore
import SwiftData
import SwiftUI

/// "Send Diagnostics…": shows the whole report first, and sends exactly
/// that text when the person presses Send. Builds without the relay's
/// address (tests, CI, unsigned builds) offer only "Save as File…".
struct SendDiagnosticsSheet: View {
    /// Taken once when the sheet opens, so what is shown is what is sent.
    let report: DiagnosticsReport
    @Environment(\.dismiss) private var dismiss
    @State private var state: SendState = .preview
    @State private var saveProblem = false
    @State private var copiedCount = 0

    enum SendState: Equatable {
        case preview
        case sending
        case sent(String)
        case failed(DiagnosticsUpload.Failure)
    }

    var body: some View {
        PaperSheet(String(localized: "Send Diagnostics"), subtitle: subtitle) {
            VStack(alignment: .leading, spacing: 10) {
                switch state {
                case .sent(let number):
                    sentView(number)
                case .failed(let failure):
                    PaperStatus(.problem, failureText(failure))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("diagnostics.send-failed")
                    reportText
                case .preview, .sending:
                    reportText
                }
                if saveProblem {
                    PaperStatus(.problem, String(localized: "Couldn't save the file."))
                        .font(.callout)
                }
            }
        } footer: {
            footer
        }
        .frame(width: 560, height: 520)
        // Opened from a Settings row, the sheet would inherit the row's
        // right-aligned text; the report and subtitle read from the left.
        .multilineTextAlignment(.leading)
        // A container, so the buttons inside keep their own identifiers
        // instead of all taking the sheet's.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diagnostics.send-sheet")
    }

    private var subtitle: String? {
        if case .sent = state { return nil }
        return String(localized: "This is everything that will be sent, to help find sync problems. No photos, memories, places, faces, names or file paths.")
    }

    private var reportText: some View {
        ScrollView {
            Text(report.text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(10)
                .accessibilityIdentifier("diagnostics.preview")
        }
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
    }

    private func sentView(_ number: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(PaperType.title)
                .imageScale(.large)
                .foregroundStyle(Paper.positive)
                .accessibilityHidden(true)
            Text(String(localized: "Sent"))
                .font(PaperType.title)
            Text(number)
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .textSelection(.enabled)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous))
                .accessibilityIdentifier("diagnostics.reference")
            Text(String(localized: "If needed, pass this number on so these diagnostics can be found."))
                .foregroundStyle(Paper.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }

    @ViewBuilder
    private var footer: some View {
        switch state {
        case .sent(let number):
            TransientCheckmark(
                trigger: copiedCount,
                label: String(localized: "Copied", table: "Settings")
            )
            .accessibilityIdentifier("diagnostics.copied")
            Button(String(localized: "Copy Number")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(number, forType: .string)
                copiedCount += 1
            }
            .accessibilityIdentifier("diagnostics.copy-number")
            Button(String(localized: "OK")) { dismiss() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("diagnostics.done")
        case .preview, .sending, .failed:
            saveAsFileButton(isPrimary: Self.endpoint == nil)
                .disabled(state == .sending)
                .accessibilityIdentifier("diagnostics.save-file")
            if state == .sending {
                WaitingLine(text: String(localized: "Sending…"))
                    .accessibilityIdentifier("diagnostics.sending")
            }
            Spacer()
            Button(String(localized: "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
            if let endpoint = Self.endpoint {
                Button(sendTitle) { send(to: endpoint) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(state == .sending)
                    .accessibilityIdentifier("diagnostics.send")
            }
        }
    }

    @ViewBuilder
    private func saveAsFileButton(isPrimary: Bool) -> some View {
        let button = Button(String(localized: "Save as File…")) {
            saveProblem = !DiagnosticsExport.save(report)
        }
        if isPrimary {
            button
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        } else {
            button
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
        state = .sending
        let request = DiagnosticsUpload.request(to: endpoint, report: report.text, details: Self.details(of: report))
        Task {
            let result = await DiagnosticsUpload.send(request)
            switch result {
            case .success(let number):
                MomentsLog.notice(.app, "diagnostics-sent")
                state = .sent(number)
                PaperAnnouncement.post(String(localized: "Sent"))
            case .failure(let failure):
                MomentsLog.notice(.app, "diagnostics-send-failed")
                state = .failed(failure)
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
        // Tests never reach the real relay, even in a build signed with
        // Local.xcconfig: UI tests point Send at a host that never answers
        // (to see the failure state), and nothing else can set it.
        if AppIdentityMigration.isTestProcess {
            return DiagnosticsUpload.endpoint(host: UserDefaults.standard.string(forKey: "MomentsFeedbackHostForTesting"))
        }
        return DiagnosticsUpload.endpoint(host: Bundle.main.object(forInfoDictionaryKey: DiagnosticsUpload.hostInfoKey) as? String)
    }

    /// Version, system and language, which the report already shows.
    static func details(of report: DiagnosticsReport) -> DiagnosticsUpload.Details {
        DiagnosticsUpload.Details(
            appVersion: "\(DiagnosticsReport.version(report.appVersion)) (\(DiagnosticsReport.version(report.buildNumber)))",
            platform: "\(report.systemName) \(DiagnosticsReport.version(ProcessInfo.processInfo.operatingSystemVersion.versionText)) · \(report.architecture)",
            language: report.language ?? "en"
        )
    }
}

private extension OperatingSystemVersion {
    var versionText: String { "\(majorVersion).\(minorVersion).\(patchVersion)" }
}

/// Opens "Send Diagnostics…" with a report taken at that moment: the
/// library's counts when a store is open, and how syncing stands.
struct SendDiagnosticsButton: View {
    var hasStore: Bool
    /// The Sharing page shows it as a link beside a sync error.
    var asLink = false
    @Environment(SharingController.self) private var sharing: SharingController?
    @State private var shown: ShownReport?

    var body: some View {
        Group {
            if hasStore {
                LibraryReportMaker(sync: sharing?.diagnostics, opensOnAppear: opensOnAppear) { shown = ShownReport(report: $0) }
            } else {
                Button(title) { shown = ShownReport(report: DiagnosticsExport.report(context: nil, sync: sharing?.diagnostics)) }
                    .onAppear {
                        if opensOnAppear { shown = ShownReport(report: DiagnosticsExport.report(context: nil, sync: sharing?.diagnostics)) }
                    }
            }
        }
        .modifier(LinkStyle(asLink: asLink))
        .accessibilityIdentifier(asLink ? "sharing.send-diagnostics" : "settings.about-send-diagnostics")
        .sheet(item: $shown) { shown in
            SendDiagnosticsSheet(report: shown.report)
        }
    }

    private var title: String { String(localized: "Send Diagnostics…") }

    /// The CI Mac's screen is shorter than the Settings window, so a UI test
    /// cannot click the last row; it asks for the sheet to open by itself.
    private var opensOnAppear: Bool {
        !asLink && AppIdentityMigration.isTestProcess && UserDefaults.standard.bool(forKey: "MomentsUITestOpensSendDiagnostics")
    }

    /// Reads the counts from the store's context, which exists only with a store.
    private struct LibraryReportMaker: View {
        let sync: SyncDiagnostics?
        let opensOnAppear: Bool
        let open: (DiagnosticsReport) -> Void
        @Environment(\.modelContext) private var modelContext

        var body: some View {
            Button(String(localized: "Send Diagnostics…")) {
                open(DiagnosticsExport.report(context: modelContext, sync: sync))
            }
            .onAppear {
                if opensOnAppear { open(DiagnosticsExport.report(context: modelContext, sync: sync)) }
            }
        }
    }

    private struct LinkStyle: ViewModifier {
        let asLink: Bool
        func body(content: Content) -> some View {
            if asLink {
                content
                    .buttonStyle(.link)
                    .foregroundStyle(Paper.accent)
            } else {
                content
            }
        }
    }
}

/// One opening of the sheet.
private struct ShownReport: Identifiable {
    let id = UUID()
    let report: DiagnosticsReport
}
