import MomentsCore
import SwiftUI

/// Settings › Memories & Daily › Who photos auto-send to (S6-iOS, mockup 06).
/// Pushed inside `SettingsPage`'s `NavigationStack` with native `.insetGrouped`
/// sections: partner auto-send, other-people pre-selection with swipe-to-unbind,
/// add/edit binding editor, and the local-only privacy explanation.
struct PersonBindingSettingsView: View {
    @Environment(PhonePeople.self) private var people: PhonePeople?
    @Environment(PhoneDailyStore.self) private var daily: PhoneDailyStore?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let pageAccessibilityIdentifier = "settings.personBindings.page"
    static let addButtonAccessibilityIdentifier = "settings.personBindings.add"
    static let privacyNoteAccessibilityIdentifier = "settings.personBindings.privacyNote"

    private var model: PersonBindingListModel {
        _ = daily?.bindingsRevision
        let summaries = (people?.people ?? []).map {
            PersonBindingPersonSummary(id: $0.id, name: $0.name, relation: $0.relation, photoCount: $0.photoCount)
        }
        return PersonBindingListModel.build(
            people: summaries,
            circles: daily?.bindingCircles ?? [],
            bindings: daily?.personBindings ?? PersonRecipientBindings()
        )
    }

    var body: some View {
        let current = model
        List {
            if !current.partnerRows.isEmpty {
                Section {
                    ForEach(current.partnerRows) { row in
                        partnerRow(row)
                            .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) { unbindButton(for: row.personID) }
                    }
                } header: {
                    bindingSectionHeader(String(localized: "Sweetheart (can auto-send)", table: "Settings"))
                } footer: {
                    bindingSectionFooter(String(localized: "Only your sweetheart can turn on auto-send. Group photos with other people always ask you to confirm.", table: "Settings"))
                }
            }

            Section {
                ForEach(current.otherRows) { row in
                    NavigationLink { PersonBindingEditorView(mode: .edit(row), model: current) } label: { otherPersonRow(row) }
                        .accessibilityIdentifier("settings.personBindings.row.\(row.personID)")
                        .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) { unbindButton(for: row.personID) }
                }
                addOrEmptyRow(model: current)
                    .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
            } header: {
                bindingSectionHeader(String(localized: "Other people (pre-selected · tap to confirm)", table: "Settings"))
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.shield.fill")
                            .font(.subheadline).foregroundStyle(Paper.positive).accessibilityHidden(true)
                        Text("On-device privacy", tableName: "Settings")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Paper.ink)
                    }
                    privacyBullet(String(localized: "Only triggers when you write a memory. Taking photos without writing never sends anything.", table: "Settings"))
                    privacyBullet(String(localized: "Face recognition stays on this iPhone. Binding rules stay in your own encrypted iCloud.", table: "Settings"))
                    privacyBullet(String(localized: "Recipients only receive that single preview photo and your words—never face boxes or names.", table: "Settings"))
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(Self.privacyNoteAccessibilityIdentifier)
                .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Paper.raised.ignoresSafeArea())
        .navigationTitle(Text("Who photos auto-send to", tableName: "Settings"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier(Self.pageAccessibilityIdentifier)
        .onAppear { daily?.reloadPersonBindings() }
    }

    @ViewBuilder
    private func addOrEmptyRow(model: PersonBindingListModel) -> some View {
        if !model.unboundBindablePeople.isEmpty {
            NavigationLink { PersonBindingEditorView(mode: .add, model: model) } label: {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(Paper.accent.opacity(0.14)).frame(width: 34, height: 34)
                        Image(systemName: "plus").font(.subheadline.weight(.semibold)).foregroundStyle(Paper.accent).accessibilityHidden(true)
                    }
                    Text("Add person binding…", tableName: "Settings")
                        .font(.body).foregroundStyle(Paper.accent).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier(Self.addButtonAccessibilityIdentifier)
        } else {
            Text(
                model.bindablePeople.isEmpty
                    ? String(localized: "Name people on your Mac first, and they will appear here.", table: "Settings")
                    : String(localized: "Everyone else is already bound.", table: "Settings")
            )
            .font(.footnote).foregroundStyle(Paper.muted)
            .fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
        }
    }

    private func partnerRow(_ row: PersonBindingListModel.Row) -> some View {
        let targetName = Self.targetDisplayName(row.binding.target, circleName: row.targetCircleName)
        return HStack(spacing: 12) {
            personAvatar(personID: row.personID, name: row.personName, isPartner: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(row.personName) → \(targetName)")
                    .font(.body.weight(.medium)).foregroundStyle(Paper.ink).fixedSize(horizontal: false, vertical: true)
                Text(
                    row.effectiveAutoSend
                        ? String(localized: "Sends when you tap send · 5 s undo", table: "Settings")
                        : String(localized: "Pre-selected · Tap send to confirm", table: "Settings")
                )
                .font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle(
                isOn: Binding(
                    get: { row.effectiveAutoSend },
                    set: { enabled in
                        withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                            _ = try? daily?.setPartnerAutoSend(enabled, for: row.personID, relation: row.relation)
                        }
                    }
                )
            ) {
                Text("Auto-send when you tap send", tableName: "Settings")
            }
            .labelsHidden().toggleStyle(.phoneSwitch)
            .accessibilityIdentifier("settings.personBindings.autoSend.\(row.personID)")
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.personBindings.row.\(row.personID)")
    }

    private func otherPersonRow(_ row: PersonBindingListModel.Row) -> some View {
        let targetName = Self.targetDisplayName(row.binding.target, circleName: row.targetCircleName)
        return HStack(spacing: 12) {
            personAvatar(personID: row.personID, name: row.personName, isPartner: false)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(row.personName) → \(targetName)")
                    .font(.body.weight(.medium)).foregroundStyle(Paper.ink).fixedSize(horizontal: false, vertical: true)
                Text("Pre-selected · Swipe to unbind", tableName: "Settings")
                    .font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("Pre-selected", tableName: "Settings")
                .font(.caption.weight(.medium)).foregroundStyle(Paper.positive)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Paper.positive.opacity(0.14), in: Capsule()).fixedSize()
        }
        .padding(.vertical, 2)
    }

    private func unbindButton(for personID: String) -> some View {
        Button(role: .destructive) {
            withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                _ = daily?.removePersonBinding(for: personID)
            }
        } label: {
            Text("Unbind", tableName: "Settings")
        }
        .accessibilityIdentifier("settings.personBindings.unbind.\(personID)")
    }

    private func personAvatar(personID: String, name: String, isPartner: Bool) -> some View {
        let face = people?.avatarSwiftUIImage(for: personID)
        let initial = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
        return PhoneAvatar(face: face, size: .row).overlay {
            if face == nil {
                Text(verbatim: initial).font(.subheadline.weight(.semibold))
                    .foregroundStyle(isPartner ? Paper.partner : Paper.muted).accessibilityHidden(true)
            }
        }
    }

    private func privacyBullet(_ line: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(verbatim: "·").font(.footnote.weight(.semibold)).foregroundStyle(Paper.muted).accessibilityHidden(true)
            Text(verbatim: line).font(.footnote).foregroundStyle(Paper.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    static func targetDisplayName(_ target: PersonRecipientTarget, circleName: String?) -> String {
        switch target {
        case .partner: String(localized: "Us two", table: "Settings")
        case .circle:
            if let circleName, !circleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { circleName }
            else { String(localized: "Circle", table: "Settings") }
        }
    }
}

private func bindingSectionHeader(_ title: String) -> some View {
    Text(verbatim: title)
        .font(.footnote.weight(.medium)).foregroundStyle(Paper.muted)
        .textCase(nil).accessibilityAddTraits(.isHeader)
}

private func bindingSectionFooter(_ text: String) -> some View {
    Text(verbatim: text)
        .font(.footnote).foregroundStyle(Paper.muted)
        .fixedSize(horizontal: false, vertical: true).textCase(nil)
}

/// Pushed editor for adding or editing a person binding inside Settings.
private struct PersonBindingEditorView: View {
    enum Mode { case add, edit(PersonBindingListModel.Row) }

    let mode: Mode
    let model: PersonBindingListModel

    @Environment(\.dismiss) private var dismiss
    @Environment(PhoneDailyStore.self) private var daily: PhoneDailyStore?
    @State private var selectedPersonID: String
    @State private var selectedTarget: PersonRecipientTarget
    @State private var autoSend: Bool

    init(mode: Mode, model: PersonBindingListModel) {
        self.mode = mode; self.model = model
        switch mode {
        case .add:
            _selectedPersonID = State(initialValue: model.unboundBindablePeople.first?.id ?? "")
            _selectedTarget = State(initialValue: .partner)
            _autoSend = State(initialValue: false)
        case .edit(let row):
            _selectedPersonID = State(initialValue: row.personID)
            _selectedTarget = State(initialValue: row.binding.target)
            _autoSend = State(initialValue: row.effectiveAutoSend)
        }
    }

    private var selectedPerson: PersonBindingPersonSummary? {
        switch mode {
        case .add: model.unboundBindablePeople.first(where: { $0.id == selectedPersonID })
        case .edit(let row): PersonBindingPersonSummary(id: row.personID, name: row.personName, relation: row.relation)
        }
    }

    private var canEnableAutoSend: Bool {
        PersonRecipientBindings.canEnableAutoSend(relation: selectedPerson?.relation, target: selectedTarget)
    }

    private var liveTargetOptions: [PersonBindingTargetOption] {
        _ = daily?.bindingsRevision
        let circles = daily?.bindingCircles ?? []
        let sortedCircles = circles.sorted {
            let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
            return cmp != .orderedSame ? cmp == .orderedAscending : $0.id < $1.id
        }
        return [PersonBindingTargetOption(target: .partner)]
            + sortedCircles.map { PersonBindingTargetOption(target: .circle($0.id), circleName: $0.name) }
    }

    private var isSelectedTargetValid: Bool {
        liveTargetOptions.contains { $0.target == selectedTarget }
    }

    var body: some View {
        List {
            if case .add = mode {
                Section {
                    ForEach(model.unboundBindablePeople) { person in
                        selectionRow(title: person.name, selected: selectedPersonID == person.id) {
                            selectedPersonID = person.id
                            if !PersonRecipientBindings.canEnableAutoSend(relation: person.relation, target: selectedTarget) { autoSend = false }
                        }
                        .accessibilityIdentifier("settings.personBindings.pickPerson.\(person.id)")
                    }
                } header: { bindingSectionHeader(String(localized: "Person", table: "Settings")) }
            }

            Section {
                ForEach(liveTargetOptions) { option in
                    selectionRow(
                        title: PersonBindingSettingsView.targetDisplayName(option.target, circleName: option.circleName),
                        selected: selectedTarget == option.target
                    ) {
                        selectedTarget = option.target
                        if !canEnableAutoSend { autoSend = false }
                    }
                    .accessibilityIdentifier("settings.personBindings.pickTarget.\(option.id)")
                }
            } header: { bindingSectionHeader(String(localized: "Send to", table: "Settings")) }

            if canEnableAutoSend {
                Section {
                    Toggle(isOn: $autoSend) {
                        Text("Auto-send when you tap send", tableName: "Settings").font(.body).foregroundStyle(Paper.ink)
                    }
                    .toggleStyle(.phoneSwitch).accessibilityIdentifier("settings.personBindings.editor.autoSend")
                    .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
                } footer: { bindingSectionFooter(String(localized: "Sends when you tap send · 5 s undo", table: "Settings")) }
            }

            Section {
                Button {
                    guard let person = selectedPerson, isSelectedTargetValid else { return }
                    _ = try? daily?.setPersonBinding(
                        for: person.id, target: selectedTarget, autoSend: canEnableAutoSend && autoSend, relation: person.relation
                    )
                    dismiss()
                } label: {
                    Text("Save binding", tableName: "Settings")
                        .font(.body.weight(.semibold)).foregroundStyle(Paper.accent).frame(maxWidth: .infinity)
                }
                .disabled(selectedPerson == nil || !isSelectedTargetValid).accessibilityIdentifier("settings.personBindings.editor.save")
                .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)

                if case .edit(let row) = mode {
                    Button(role: .destructive) {
                        _ = daily?.removePersonBinding(for: row.personID)
                        dismiss()
                    } label: {
                        Text("Remove binding", tableName: "Settings").font(.body).frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("settings.personBindings.editor.remove")
                    .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Paper.raised.ignoresSafeArea())
        .navigationTitle(
            mode.isAdd
                ? String(localized: "Add person binding…", table: "Settings")
                : String(localized: "Edit person binding", table: "Settings")
        )
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.personBindings.editor")
        .onAppear { daily?.reloadPersonBindings() }
    }

    private func selectionRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(verbatim: title).font(.body).foregroundStyle(Paper.ink)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark").font(.subheadline.weight(.semibold)).foregroundStyle(Paper.accent).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .tint(Paper.ink)
        .listRowBackground(Paper.well).listRowSeparatorTint(Paper.line)
    }
}

private extension PersonBindingEditorView.Mode {
    var isAdd: Bool { if case .add = self { true } else { false } }
}
