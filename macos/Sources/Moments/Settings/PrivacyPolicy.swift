import SwiftUI

/// The privacy policy as both apps show it, in the person's language.
/// docs/privacy.md holds the same words for App Store Connect, which needs a
/// web address; tests/test_privacy_policy.py keeps the two equal. What it
/// says must stay true to "What each flow sends off the device" in
/// docs/architecture.md.
enum PrivacyPolicy {
    struct Part: Identifiable {
        let title: String
        let text: String
        var id: String { title }
    }

    /// Who answers for Moments and where to write, as the owner decided
    /// (2026-12-29). This address is for the policy and TestFlight only.
    static let contact = "OA\n2788725821@qq.com"

    static var parts: [Part] {
        [
            Part(
                title: String(localized: "Your photos and words", table: "Settings"),
                text: String(localized: "Moments has no ads and does not track you. Your photos, words and people stay on your devices and in your own iCloud. We can’t see them.", table: "Settings")
            ),
            Part(
                title: String(localized: "Sharing"),
                text: String(localized: "When you share a chapter, the other person sees its photos, its words and where the photos were taken. What you send to Daily carries your name in Moments and the name of the place, but no exact location. You decide who you share with.", table: "Settings")
            ),
            Part(
                title: String(localized: "Place names and weather", table: "Settings"),
                text: String(localized: "To find a place name, Moments sends the photo’s location to Apple. If you search for a place, Apple receives the words you type. For that day’s weather it sends only a rough location (about 10 km) and the date. You can turn the weather off in Settings.", table: "Settings")
            ),
            Part(
                title: String(localized: "AI", table: "Settings"),
                text: String(localized: "If you connect an AI service, it receives the words you two wrote, chapter names, dates, place names and facts about a chapter, such as how far it was from home and what its photos show. To pick a cover or draw a film it also receives small copies of photos, and for a film who is in them. You can turn AI off in Settings.", table: "Settings")
            ),
            Part(
                title: String(localized: "Film relay", table: "Settings"),
                text: String(localized: "On the Mac you can connect a relay for chapter films. If the person who shares with you has one, your Mac connects to it by itself. For a film or its characters, the relay and its AI receive photos in smaller copies, some of them large, the chapter’s words, dates and places, a rough route and who is in the photos. The relay belongs to whoever set it up. The AI switch does not turn it off; disconnect it in Settings.", table: "Settings")
            ),
            Part(
                title: String(localized: "Diagnostics"),
                text: String(localized: "“Send Diagnostics” shows you everything before you send it to us. It holds no photos and none of your memories. It reaches us through our own server, which sees your IP address, and we keep it in a private place on GitHub.", table: "Settings")
            ),
            Part(
                title: String(localized: "TestFlight", table: "Settings"),
                text: String(localized: "If you use Moments through TestFlight, Apple passes on to us the feedback, screenshots and crash reports from it.", table: "Settings")
            ),
            Part(
                title: String(localized: "Downloads", table: "Settings"),
                text: String(localized: "Mac updates and slideshow music come from GitHub. GitHub sees your IP address, but nothing from your library. The invitation page is on GitHub too. GitHub sees the IP address of anyone who opens it, but not the invitation.", table: "Settings")
            ),
            Part(
                title: String(localized: "Deleting your data", table: "Settings"),
                text: String(localized: "You can delete photos and words in Moments. To remove your library, delete Moments from all your devices and, on the Mac, the folders in Library/Application Support whose names begin with “Moments”, then delete what Moments keeps in your iCloud settings. Small widget pictures, a few of the words, names and places shown with them, and settings can stay in the Library folder on the Mac. To have diagnostics deleted, write to us.", table: "Settings")
            ),
            Part(title: String(localized: "Contact", table: "Settings"), text: contact),
        ]
    }
}

/// The policy's text, for the Mac's sheet and the iPhone's page.
struct PrivacyPolicyText: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(PrivacyPolicy.parts) { (part: PrivacyPolicy.Part) in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: part.title)
                        .font(.body.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: part.text)
                        .font(.body)
                        .textSelection(.enabled)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(Paper.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if os(macOS)
/// "Privacy Policy…" in the About section, and the sheet it opens.
struct PrivacyPolicyButton: View {
    @State private var isShown = false

    var body: some View {
        Button(String(localized: "Privacy Policy…", table: "Settings")) { isShown = true }
            .accessibilityIdentifier("settings.about-privacy")
            .sheet(isPresented: $isShown) { PrivacyPolicySheet() }
    }
}

private struct PrivacyPolicySheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PaperSheet(String(localized: "Privacy Policy", table: "Settings")) {
            ScrollView { PrivacyPolicyText() }
        } footer: {
            Button(String(localized: "Done")) { dismiss() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("privacy.done")
        }
        .frame(width: 560, height: 520)
        // Opened from a Settings row, the sheet would inherit the row's
        // right-aligned text.
        .multilineTextAlignment(.leading)
        .onExitCommand { dismiss() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("privacy.sheet")
    }
}
#endif
