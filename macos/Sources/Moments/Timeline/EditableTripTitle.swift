import SwiftUI
import SwiftData

/// A trip's name that turns into a field on double-click, like a Finder
/// name: Return or clicking elsewhere saves, Escape cancels. The typed name
/// goes into `overrideName`, so the default name is kept underneath and an
/// emptied field goes back to it.
struct EditableTripTitle: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(SharingController.self) private var sharing: SharingController?
    let tripID: String
    let title: String
    var font: Font = PaperType.title
    /// A single click; it waits until the click cannot become a double-click,
    /// so starting a rename never runs it.
    var onClick: (() -> Void)? = nil
    @State private var isEditing = false
    @State private var draft = ""
    /// What the field held when it opened.
    @State private var filled = ""
    @State private var refusalMessage: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if isEditing {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .font(font)
                    .foregroundStyle(Paper.ink)
                    .focused($isFocused)
                    .frame(minWidth: 180)
                    .fixedSize()
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(Paper.muted.opacity(0.7))
                            .frame(height: 1.5)
                    }
                    // The field appears first, then takes focus.
                    .onAppear { DispatchQueue.main.async { isFocused = true } }
                    .onSubmit { commit() }
                    .onExitCommand { isEditing = false }
                    .onChange(of: isFocused) { _, focused in
                        if !focused { commit() }
                    }
                    .accessibilityIdentifier("trip.rename.\(tripID)")
            } else {
                Text(title)
                    .font(font)
                    .foregroundStyle(Paper.ink)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        draft = title
                        filled = title
                        isEditing = true
                    }
                    .onTapGesture(count: 1) { onClick?() }
                    .help(String(localized: "Double-click to rename"))
                    .accessibilityIdentifier("trip.title.\(tripID)")
                    .accessibilityAction(named: Text(String(localized: "Rename"))) {
                        draft = title
                        filled = title
                        isEditing = true
                    }
            }
            if let refusalMessage {
                Text(refusalMessage)
                    .font(.caption)
                    .foregroundStyle(Paper.muted)
                    .accessibilityIdentifier("trip.rename.refused.\(tripID)")
            }
        }
        .savesBeforeQuit(when: isEditing) { commit() }
        .task(id: refusalMessage) {
            guard refusalMessage != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { refusalMessage = nil }
        }
    }

    private func commit() {
        guard isEditing else { return }
        isEditing = false
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != title, TripRenaming.isTyped(draft, filled: filled) else { return }
        let id = tripID
        guard let trip = try? modelContext.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first else { return }
        if !TripRenaming.rename(trip, to: value, context: modelContext, sharing: sharing) {
            refusalMessage = PrivateChapterNamePolicy.offlineRefusalMessage
        }
    }
}

enum TripRenaming {
    /// Whether the person changed what the field held when it opened. Left as
    /// it was, it is not theirs to save: a sync may have brought another name
    /// meanwhile, and the old one may be the partner's.
    static func isTyped(_ draft: String, filled: String) -> Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines) != filled.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An empty name goes back to the trip's default name.
    /// Returns `false` and leaves `Trip` untouched when a partner tries to
    /// rename a received shared chapter before sync can save her private name.
    @MainActor
    @discardableResult
    static func rename(_ trip: Trip, to name: String, context: ModelContext, sharing: SharingController? = nil, defaults: any DecisionStore = TripAssignmentLocks.store) -> Bool {
        let activeSharing = sharing ?? SharingController.current
        if let activeSharing, activeSharing.canSetPrivateChapterName(for: trip.id) {
            _ = activeSharing.setPrivateChapterName(name, for: trip.id, realName: trip.effectiveName)
            return true
        }
        if TripRegrouping.isPartnerReceivedChapter(trip, sharing: activeSharing, context: context) {
            return false
        }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let override: String? = value.isEmpty || value == trip.name ? nil : value
        // Confirming the name as it is does not make it one's own.
        guard trip.overrideName != override else { return true }
        let log = TripCorrectionSnapshotBuilder(context: context)
        let before = [log.trip(trip)]
        trip.overrideName = override
        TypedChapterNameStore.note(override, for: trip.id, defaults: defaults)
        trip.updatedAt = .now
        if override != nil { trip.updatedBy = MomentsAccount.localID }
        context.saveOrReport()
        TripCorrectionRecorder.record(.rename, before: before, after: [log.trip(trip)])
        return true
    }
}
