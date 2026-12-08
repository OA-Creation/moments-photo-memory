import MomentsCore
import SwiftUI

/// AI organizing, in a few rows: on or off, which model, and for a custom
/// model its address, name and key. On by default with the on-device model;
/// a custom model is whatever service the person points it at. Only
/// sections, so it can sit in any settings Form.
struct AISettingsSections: View {
    @AppStorage(AISettings.enabledKey, store: AISettings.store) private var enabled = true
    @AppStorage(AISettings.engineKey, store: AISettings.store) private var engineRaw = AISettings.defaultEngine.rawValue
    @AppStorage(AISettings.modelKey, store: AISettings.store) private var model = ""
    @AppStorage(AISettings.baseURLKey, store: AISettings.store) private var baseURL = ""
    @State private var apiKey = ""
    /// Only a key the person typed is ever written, so a failed keychain read
    /// can't erase the stored key.
    @State private var keyEdited = false
    /// The custom model's key in the keychain and the host it was typed
    /// for: the key box shows it only while the address is on that host
    /// (12-05 review, item 25).
    @State private var keptKey: String?
    @State private var keptHost: String?
    /// The fields the person changed since Settings opened or last asked
    /// the model. It is asked by itself only once all three are new; after
    /// a change to one or two, when the person clicks Test connection
    /// (12-05 review, item 25).
    @State private var edited: Set<AIKeyGuard.Field> = []
    /// AI was turned on or the custom model chosen, and the setup has not
    /// been tested since.
    @State private var switchPending = false
    /// Test connection was clicked: the next check asks the model at once.
    @State private var testAsked = false
    @State private var testClicks = 0
    /// The throttle has heard of every edit here (`AIThrottle`): saving the
    /// key tells it, and so do the connection test, a whole setup left
    /// untested, and closing Settings first.
    @State private var throttleHeard = true
    @State private var status: ConnectionStatus = .idle
    @State private var showsDetails = false
    /// AI on or off and which model, as last checked, to tell a switch from
    /// Settings opening.
    @State private var seenSetup: String?

    private enum ConnectionStatus: Equatable {
        case idle
        case incomplete
        case testing
        case connected
        case failed(AIFailure)
    }

    /// Tests in a row for a failure that comes right by itself (no network,
    /// too many requests, the service's own trouble): the first and two more.
    private static let attempts = 3

    private var engine: AIEngine {
        AIEngine(rawValue: engineRaw) ?? .onDevice
    }

    var body: some View {
        Section {
            Toggle(String(localized: "Organize memories with AI after you write"), isOn: $enabled)
                .accessibilityIdentifier("settings.ai-enabled")
                // Where "Go to Settings" under a memory leads.
                .id(SettingsJump.ai)
                // On one row, not the Section: a Form applies a Section's
                // modifiers to each of its rows.
                .onAppear {
                    AISettings.moveOldAnthropicSetup()
                    AISettings.tieKeptKey()
                    if case .found(let key) = AIKeychain.lookup(for: .openAICompatible) { keptKey = key } else { keptKey = nil }
                    keptHost = AISettings.load().keyHost
                    apiKey = AIKeyGuard.keyShown(kept: keptKey, keyHost: keptHost, address: baseURL)
                    keyEdited = false
                    // Nothing changed yet this time Settings is open.
                    edited = []
                    switchPending = false
                    testAsked = false
                }
                .onDisappear {
                    storeKey()
                    // Closed before the throttle heard of an edit: it
                    // hears of it now, or the key before would stay its
                    // service's.
                    if !throttleHeard { tellTheThrottle() }
                }
                // Saves the key and checks the connection once typing
                // settles; a newer edit cancels the wait.
                .task(id: "\(enabled)|\(engineRaw)|\(baseURL)|\(model)|\(apiKey)|\(testClicks)") { await checkConnection() }
            if enabled {
                Picker(String(localized: "Model"), selection: $engineRaw) {
                    Text(String(localized: "On this Mac")).tag(AIEngine.onDevice.rawValue)
                    Text(String(localized: "Custom")).tag(AIEngine.cloud.rawValue)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.ai-engine")
                switch engine {
                case .onDevice:
                    LabeledContent(String(localized: "Status")) {
                        VStack(alignment: .trailing, spacing: 2) {
                            if let reason = AppleOnDeviceOrganizer.unavailableReason() {
                                Text(reason).foregroundStyle(Paper.muted)
                            } else {
                                PaperStatus(.done, String(localized: "Ready"))
                            }
                            LastOrganizeFailureStatus()
                        }
                    }
                    .font(.callout)
                case .cloud:
                    TextField(String(localized: "Address"), text: edited($baseURL, as: .address), prompt: Text(verbatim: "https://example.com/v1"))
                        .accessibilityIdentifier("settings.ai-address")
                    TextField(String(localized: "Model name"), text: edited($model, as: .model), prompt: Text(verbatim: "model-name"))
                        .accessibilityIdentifier("settings.ai-model")
                    SecureField(String(localized: "API key"), text: Binding(
                        get: { apiKey },
                        set: { (typed: String) in
                            // Focus writes back the same key: not a change.
                            guard typed != apiKey else { return }
                            apiKey = typed
                            keyEdited = true
                            markEdited(.key)
                        }
                    ))
                    .onSubmit { storeKey() }
                    .accessibilityIdentifier("settings.ai-key")
                    LabeledContent(String(localized: "Status")) {
                        VStack(alignment: .trailing, spacing: 6) {
                            statusView
                            Button(String(localized: "Test connection")) {
                                testAsked = true
                                testClicks += 1
                            }
                            .disabled(status == .testing)
                            .accessibilityIdentifier("settings.ai-test")
                        }
                    }
                    .font(.callout)
                    if case .failed(let failure) = status, !failure.details.isEmpty {
                        // The service's own words, for anyone helping. A
                        // button rather than a DisclosureGroup, whose triangle
                        // a grouped Form hangs outside the section's box,
                        // where clicks on it went nowhere.
                        Button {
                            showsDetails.toggle()
                        } label: {
                            Label(String(localized: "Details"), systemImage: showsDetails ? "chevron.down" : "chevron.right")
                                .labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.link)
                        .font(.callout)
                        .accessibilityIdentifier("settings.ai-details-toggle")
                        if showsDetails {
                            Text(failure.details)
                                .font(.callout)
                                .foregroundStyle(Paper.muted)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("settings.ai-details")
                        }
                    }
                }
            }
        } footer: {
            Text(footer)
        }
    }

    /// Only a different value counts: a field that takes the focus (as the
    /// address does when Settings opens) writes back what it shows, which
    /// must not test the connection or replace the last failure shown.
    private func edited(_ binding: Binding<String>, as field: AIKeyGuard.Field) -> Binding<String> {
        Binding(get: { binding.wrappedValue }, set: { (typed: String) in
            guard typed != binding.wrappedValue else { return }
            // An address on another host, or a half-typed one, never gets
            // the key typed for this one: the box empties, and a key typed
            // in it but not kept yet goes with it (12-05 review, item 25).
            if field == .address, AIKeyGuard.changesHost(from: binding.wrappedValue, to: typed) {
                apiKey = AIKeyGuard.keyShown(kept: keptKey, keyHost: keptHost, address: typed)
                keyEdited = false
                edited.remove(.key)
            }
            binding.wrappedValue = typed
            markEdited(field)
        })
    }

    /// What the person types here is the custom model from now on, even if
    /// an old Anthropic setup could not be moved over yet.
    private func markEdited(_ field: AIKeyGuard.Field) {
        edited.insert(field)
        // A switch is tested as it was; once something is changed by hand,
        // the fields say when.
        switchPending = false
        throttleHeard = false
        AISettings.store.set(CloudProvider.openAICompatible.rawValue, forKey: AISettings.providerKey)
    }

    private var footer: String {
        let words = String(localized: "Your words are never changed. What AI adds is marked AI and can be undone.")
        guard enabled else { return words }
        switch engine {
        case .onDevice:
            return String(localized: "Runs on this Mac when it can, and then your words never leave it. When it can't, a custom model is used if you set one up.") + " " + words
        case .cloud:
            return String(localized: "Only the words you wrote, the photo's date and its place name are sent. Never the photo itself or GPS coordinates.")
                + " " + String(localized: "The key is kept in your Mac's keychain.") + " " + words
        }
    }

    @ViewBuilder
    private var statusView: some View {
        switch status {
        case .idle:
            // Nothing tested now: the last time words couldn't be organized.
            LastOrganizeFailureStatus()
        case .incomplete:
            Text(String(localized: "Fill in the address, model name and API key.")).foregroundStyle(Paper.muted)
                .accessibilityIdentifier("settings.ai-status")
        case .testing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(String(localized: "Testing…")).foregroundStyle(Paper.muted)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.ai-status")
        case .connected:
            PaperStatus(.done, String(localized: "Connected."))
                .accessibilityIdentifier("settings.ai-status")
        case .failed(let failure):
            // A clock when Moments tries again by itself, a triangle when
            // the person has to change something.
            PaperStatus(failure.fixesItself ? .waiting : .problem, failure.message)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.ai-status")
        }
    }

    private func storeKey() {
        guard keyEdited else { return }
        // Tied to the host it was typed for (12-05 review, item 25).
        if AISettings.keepKey(apiKey, forAddress: baseURL) {
            let trimmed: String = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            keptKey = trimmed.isEmpty ? nil : trimmed
            keptHost = AISettings.load().keyHost
        }
        keyEdited = false
        // Before anything can ask with it: tested or not, the key saved is
        // its service's from now on.
        tellTheThrottle()
        NotificationCenter.default.post(name: .aiKeySaved, object: nil)
    }

    /// Tells the throttle of the setup here now (`AIThrottle`); told again
    /// unchanged, what its service has out still counts.
    private func tellTheThrottle() {
        throttleHeard = true
        let setUp = customSetUp()
        Task { await AIThrottle.shared.forget(setUp: setUp) }
    }

    private func checkConnection() async {
        let asked = testAsked
        testAsked = false
        let setup = "\(enabled)|\(engineRaw)"
        let switched = seenSetup.map { $0 != setup } ?? false
        seenSetup = setup
        guard enabled, engine == .cloud else {
            switchPending = false
            status = .idle
            // Switched to the on-device model, and it can run here: words
            // kept from failed tries go to it.
            if switched, enabled, engine == .onDevice, AppleOnDeviceOrganizer.unavailableReason() == nil {
                AISettings.noteSetupWorks()
            }
            return
        }
        // Wait for typing or pasting to settle; a click on Test connection
        // goes at once.
        if !asked {
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
        }
        // Turning AI on or choosing the custom model is a change too: a
        // setup already filled in is tested, and words kept from failed
        // tries go once it answers. Its key is still with the host it was
        // typed for. An edit before this settles it instead.
        if switched { switchPending = true }
        storeKey()
        let filledIn = [baseURL, model, apiKey].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard filledIn, Self.looksLikeAddress(baseURL) else {
            // Not tested (an address the test won't try, say), but a whole
            // setup all the same: the throttle hears of it now.
            if !throttleHeard, customSetUp() != nil { tellTheThrottle() }
            // A switch to a setup not filled in tests nothing later.
            switchPending = false
            status = .incomplete
            return
        }
        // Never by itself after a change to one or two fields: a half-typed
        // address must not receive the key (12-05 review, item 25).
        guard AIKeyGuard.testsConnection(asked: asked, switched: switchPending, edited: edited) else {
            // Not tested until Test connection is clicked, but a whole
            // setup all the same: the throttle hears of it now.
            if !throttleHeard, customSetUp() != nil { tellTheThrottle() }
            status = .idle
            return
        }
        // Asked now: from here on, a change to one or two fields waits for
        // Test connection again.
        switchPending = false
        edited = []
        // The throttle hears of the setup before the test asks it
        // (`AIThrottle`): every service starts over, or just its pace for
        // its own service set up again as it was, and the key set up now is
        // its service's: one a page read before the change is an old one.
        throttleHeard = true
        await AIThrottle.shared.forget(setUp: customSetUp())
        status = .testing
        // A failure that comes right by itself is tested again after the
        // wait the service asked for (or 20 seconds); any edit here starts over.
        for attempt in 1...Self.attempts {
            let failure = await testOnce()
            guard !Task.isCancelled else { return }
            guard var failure else {
                status = .connected
                // Words kept from failed tries go now, and chapters the
                // model missed are judged again.
                AISettings.noteSetupWorks()
                return
            }
            MomentsLog.aiConnectionTestFailed(failure)
            let pause = attempt < Self.attempts ? failure.pauseBeforeAskingAgain() : nil
            // "Trying again in 20 seconds" only when this test does.
            if pause == nil { failure.retryAfter = nil }
            if status != .failed(failure) { showsDetails = false }
            status = .failed(failure)
            guard let pause else { return }
            do { try await Task.sleep(for: .seconds(pause)) } catch { return }
        }
    }

    /// The custom model as set up here now; nil while something is missing.
    private func customSetUp() -> AIEndpoint? {
        var settings = AISettings.load()
        settings.provider = .openAICompatible
        return try? NoteOrganizerFactory.cloudEndpoint(settings: settings).get()
    }

    /// Asks the custom model to organize a sample note, waiting half a
    /// minute at most: nil when it answered, otherwise why not.
    private func testOnce() async -> AIFailure? {
        var settings = AISettings.load()
        settings.provider = .openAICompatible
        var organizer = NoteOrganizerFactory.cloudOrganizer(settings: settings, apiKey: AIKeychain.key(for:))
        organizer.wait = AIConnection.testingWait
        organizer.send = { request in try await AIConnection.testing.data(for: request) }
        do {
            _ = try await organizer.organize(NoteOrganizerContext(noteText: String(localized: "The café by the river was quiet in the afternoon.")))
            return nil
        } catch {
            do {
                return try AIFailure.reading(error)
            } catch {
                // Cancelled by an edit: the caller sees that and says nothing.
                return Task.isCancelled ? nil : AIFailure(.other)
            }
        }
    }

    /// A whole web address: http or https and a host with a dot (or localhost).
    static func looksLikeAddress(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return false }
        return host.contains(".") || host == "localhost"
    }
}
