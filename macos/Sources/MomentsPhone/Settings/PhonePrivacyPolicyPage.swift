import SwiftUI

/// The privacy policy, pushed from the About section of Settings.
struct PhonePrivacyPolicyPage: View {
    var body: some View {
        ScrollView {
            PrivacyPolicyText()
                .padding(.horizontal, PhoneMetrics.screenInset)
                .padding(.top, 12)
                .padding(.bottom, 20)
        }
        .background(Paper.raised.ignoresSafeArea())
        .navigationTitle(Text("Privacy Policy", tableName: "Settings"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("privacy.page")
    }
}
