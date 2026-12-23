import AppKit
import MomentsCore
import SwiftUI

/// Whether the memory book sheets show the whole book, where single pages can
/// be changed. On unless switched off: `-MomentsAlbumPreview NO` brings the
/// old sheets back for one launch.
enum AlbumPreviewFlag {
    static let defaultsKey = "MomentsAlbumPreview"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) == nil || defaults.bool(forKey: defaultsKey)
    }
}

/// The left and right arrow keys, wherever the keyboard focus is in the
/// window: after a click on an arrow, in the strip or on a setting. As
/// shortcuts of the arrow buttons they did nothing after such a click.
struct PageTurnKeys: NSViewRepresentable {
    /// Turns by one spread back (-1) or on (1); false at the book's ends.
    let turn: (Int) -> Bool

    /// Nil leaves the key alone: another key, one pressed with a modifier,
    /// or a text field or segmented control that uses the arrows itself.
    static func step(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, responder: NSResponder?) -> Int? {
        guard modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
              !(responder is NSText), !(responder is NSSegmentedControl) else { return nil }
        switch keyCode {
        case 123: return -1
        case 124: return 1
        default: return nil
        }
    }

    func makeNSView(context: Context) -> KeyView { KeyView() }

    func updateNSView(_ view: KeyView, context: Context) {
        view.turn = context.environment.isEnabled ? turn : nil
    }

    static func dismantleNSView(_ view: KeyView, coordinator: ()) { view.stop() }

    final class KeyView: NSView {
        var turn: ((Int) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let isHandled = MainActor.assumeIsolated { self?.handles(event) ?? false }
                return isHandled ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handles(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil, let turn,
                  let step = PageTurnKeys.step(keyCode: event.keyCode, modifiers: event.modifierFlags, responder: window.firstResponder)
            else { return false }
            return turn(step)
        }
    }
}

/// The whole book to look through: one spread large, all of them in a strip.
struct AlbumBookView: View {
    /// Nil until the first layout is there.
    let book: AlbumBook?
    /// The year is being read or laid out; false after a failure.
    let isWaiting: Bool
    @Binding var spread: Int
    /// The page being changed.
    @Binding var selectedPage: AlbumPageInfo?
    /// Off while names are typed beside the book: the keys move in the text.
    let usesArrowKeys: Bool

    @State private var stripPosition: Int?

    init(book: AlbumBook?, isWaiting: Bool, spread: Binding<Int>, selectedPage: Binding<AlbumPageInfo?>, usesArrowKeys: Bool = true) {
        self.book = book
        self.isWaiting = isWaiting
        _spread = spread
        _selectedPage = selectedPage
        self.usesArrowKeys = usesArrowKeys
        _stripPosition = State(initialValue: spread.wrappedValue)
    }

    var body: some View {
        VStack(spacing: 10) {
            if let book, !book.pages.isEmpty {
                let spreads = AlbumSpread.all(pageCount: book.pages.count)
                let current = min(max(0, spread), spreads.count - 1)
                stage(book, spreads[current], current: current, count: spreads.count)
                    .background {
                        PageTurnKeys { step in
                            guard usesArrowKeys, spreads.indices.contains(current + step) else { return false }
                            turn(to: current + step)
                            return true
                        }
                    }
                Text(verbatim: book.name(of: spreads[current]) + " · " + AlbumBook.numbers(of: spreads[current]))
                    .font(.callout).foregroundStyle(Paper.muted).lineLimit(1)
                    .accessibilityIdentifier("recapPDF.spreadName")
                strip(book, spreads, current: current)
            } else {
                Color.clear
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
        .overlay {
            if isWaiting {
                WaitingIndicator(explanation: String(localized: "Laying out pages…", table: "Review"))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recapPDF.preview")
    }

    private func stage(_ book: AlbumBook, _ shown: AlbumSpread, current: Int, count: Int) -> some View {
        GeometryReader { geometry in
            let arrows: CGFloat = 80
            let ratio = CGFloat(book.metrics.pageWidth / book.metrics.pageHeight)
            let width = max(1, min(geometry.size.height * ratio, (geometry.size.width - arrows) / 2))
            HStack(spacing: 12) {
                arrow("chevron.left", String(localized: "Previous Page", table: "Review"), id: "recapPDF.previousPage", enabled: current > 0) {
                    turn(to: current - 1)
                }
                pages(book, shown, width: width, canSelect: true)
                    .shadow(color: Paper.shadow.opacity(0.12), radius: 8, y: 3)
                    .frame(width: width * 2)
                arrow("chevron.right", String(localized: "Next Page", table: "Review"), id: "recapPDF.nextPage", enabled: current < count - 1) {
                    turn(to: current + 1)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    private func arrow(_ symbol: String, _ label: String, id: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold)).frame(width: 28, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(enabled ? Paper.ink : Paper.muted.opacity(0.4)).disabled(!enabled)
        .help(label).accessibilityLabel(label).accessibilityIdentifier(id)
    }

    private func turn(to next: Int) {
        spread = next
        selectedPage = nil
    }

    private func pages(_ book: AlbumBook, _ shown: AlbumSpread, width: CGFloat, canSelect: Bool = false) -> some View {
        let selected = canSelect ? selectedPage?.index(in: book.pages) : nil
        return HStack(spacing: 0) {
            ForEach(shown.pages, id: \.self) { index in
                AlbumPageView(book: book, page: book.pages[index], isCover: index == 0, width: width)
                    .overlay(alignment: index.isMultiple(of: 2) ? .leading : .trailing) {
                        if shown.pages.count == 2 { AlbumFold(towardsRight: !index.isMultiple(of: 2)).frame(width: width * 0.07) }
                    }
                    .accessibilityElement()
                    .accessibilityLabel(book.spokenPage(index))
                    .modifier(PageSelection(page: canSelect ? book.pages[index].album : nil, isSelected: index == selected, selection: $selectedPage))
            }
        }
    }

    private func strip(_ book: AlbumBook, _ spreads: [AlbumSpread], current: Int) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 16) {
                ForEach(spreads) { item in
                    let isCurrent = item.id == current
                    Button { turn(to: item.id) } label: {
                        VStack(spacing: 5) {
                            pages(book, item, width: 34)
                                .padding(3)
                                .overlay {
                                    if isCurrent { RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous).strokeBorder(Paper.accent, lineWidth: 2) }
                                }
                            Text(book.name(of: item)).font(.caption).lineLimit(1)
                                .foregroundStyle(isCurrent ? Paper.accent : Paper.muted)
                                .frame(maxWidth: 92)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(book.name(of: item) + " · " + AlbumBook.numbers(of: item))
                    .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("recapPDF.spread.\(item.id)")
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 4)
        }
        .scrollPosition(id: $stripPosition, anchor: .center)
        .frame(height: 82)
        .onChange(of: current) { _, now in stripPosition = now }
    }
}

extension AlbumBookView {
    /// The sheet around it: as large as the window allows, never smaller
    /// than the year book's picker.
    static func sheetSize(in window: CGSize?) -> CGSize {
        guard let window else { return CGSize(width: 870, height: 520) }
        return CGSize(width: min(1_040, max(870, window.width - 60)), height: min(690, max(520, window.height - 80)))
    }
}

/// One setting beside the book: its name, then its control.
struct AlbumSettingRow<Control: View>: View {
    let label: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(.callout).foregroundStyle(Paper.ink).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

/// Lets a page be clicked to change it. The cover and the map pages only show.
private struct PageSelection: ViewModifier {
    let page: AlbumPageInfo?
    let isSelected: Bool
    @Binding var selection: AlbumPageInfo?

    func body(content: Content) -> some View {
        if let page {
            content
                .overlay { if isSelected { Rectangle().strokeBorder(Paper.accent, lineWidth: 3) } }
                .contentShape(Rectangle())
                .onTapGesture { selection = isSelected ? nil : page }
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { selection = isSelected ? nil : page }
                .accessibilityIdentifier("recapPDF.page")
        } else {
            content
        }
    }
}
