import MomentsCore
import SwiftUI

/// Mac Moments calendar view: 7-column month grid with cover thumbnails,
/// writer/dual-contributor dots, day quick-look drawer, and "Through the Year"
/// (四季时光) 12-month gentle tone overview (P-FilterCal #41).
struct CalendarBrowseView: View {
    let visibleItemIDs: [String]
    let rebuildKey: Int
    let itemByID: [String: MediaItem]
    let memories: [Memory]
    let dayMemories: [CollectionMemory]
    let onOpenViewer: (String, [String]) -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(\.calendar) private var calendar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let policy = MacCalendarPolicy.recommended
    @State private var snapshot: CalendarBrowseSnapshot = .empty
    @State private var hasBuilt = false
    @State private var shownMonth: CalendarYearMonth?
    @State private var selectedDayKey: CalendarDayKey?
    @State private var showingYearOverview = false
    @State private var zoomFrames = CalendarZoomFrames()
    @State private var yearPosition = ScrollPosition(idType: CalendarMonthSummary.ID.self)

    private var motionReduced: Bool {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-MomentsUITestReduceMotion") { return true }
        if arguments.contains("-MomentsUITestForceMotion") { return false }
        #endif
        return reduceMotion
    }

    private var activeMonth: CalendarYearMonth { shownMonth ?? snapshot.index.initialMonth(today: .now, calendar: calendar) }
    private var monthSummary: CalendarMonthSummary { snapshot.index.monthSummary(for: activeMonth) }
    private var taskRebuildKey: Int { CalendarRebuildIdentity.taskKey(baseKey: rebuildKey, calendar: calendar) }
    private var selectedDay: CalendarDaySummary? {
        if let key = selectedDayKey, let exact = monthSummary.day(for: key) { return exact }
        let fallback = monthSummary.defaultSelectedDayKey(today: CalendarDayKey(date: .now, calendar: calendar))
        return fallback.flatMap { monthSummary.day(for: $0) }
    }

    var body: some View {
        Group {
            if !hasBuilt {
                ZStack { Color.clear; WaitingIndicator() }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CalendarZoomStack(
                    showsYear: showingYearOverview && policy.showsYearOverview, monthID: monthSummary.id,
                    frames: zoomFrames, cardRadius: PaperRadius.card, reduceMotion: motionReduced,
                    // The month's own card is in sight, so the month has a place to go.
                    // In the middle: aimed at the lower edge, December ended up
                    // 47 points below it. The first and last rows stop at the page's ends.
                    onYear: { yearPosition = ScrollPosition(id: monthSummary.id, anchor: .center) },
                    onTurn: { showingYearOverview = $0 },
                    month: { monthBrowseContent }, year: { yearOverviewContent }
                )
            }
        }
        .task(id: taskRebuildKey) {
            let input = CalendarBrowseBuilder.extractInput(visibleItemIDs: visibleItemIDs, store: store, memories: memories, dayMemories: dayMemories)
            let cal = calendar
            let pol = policy.calendarPolicy
            let built = await Task.detached(priority: .userInitiated) {
                CalendarBrowseBuilder.build(input: input, calendar: cal, policy: pol)
            }.value
            guard !Task.isCancelled else { return }
            snapshot = built
            hasBuilt = true
            let todayKey = CalendarDayKey(date: .now, calendar: calendar)
            if let current = shownMonth, built.index.monthSummary(for: current).photoCount > 0 {
                if let sel = selectedDayKey, built.index.monthSummary(for: current).day(for: sel) != nil { return }
                selectedDayKey = built.index.monthSummary(for: current).defaultSelectedDayKey(today: todayKey)
            } else {
                let target = built.index.initialMonth(today: .now, calendar: calendar)
                shownMonth = target
                selectedDayKey = built.index.monthSummary(for: target).defaultSelectedDayKey(today: todayKey)
            }
        }
    }

    // MARK: - Month View

    private var monthBrowseContent: some View {
        let symbols = CalendarBrowseBuilder.weekdaySymbols(calendar: calendar)
        let slots = CalendarDayCellModel.slots(for: monthSummary, contributorsByDay: snapshot.contributorsByDay, calendar: calendar)
        let activeKey = selectedDay?.dayKey
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 7)
        return HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    monthHeaderBar

                    LazyVGrid(columns: columns, spacing: 0) {
                        ForEach(Array(symbols.enumerated()), id: \.offset) { _, symbol in
                            Text(symbol).font(.caption.weight(.semibold)).foregroundStyle(Paper.muted).frame(maxWidth: .infinity)
                        }
                    }

                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(slots) { cell in
                            if let dayKey = cell.dayKey {
                                CalendarDayTile(
                                    cell: cell,
                                    coverItem: cell.coverPhotoID.flatMap { itemByID[$0] ?? store.liveItem(id: $0) },
                                    isSelected: dayKey == activeKey,
                                    accessibilityLabel: CalendarBrowseBuilder.dayCellAccessibilityLabel(for: cell, calendar: calendar)
                                ) { selectedDayKey = dayKey }
                            } else {
                                Color.clear.aspectRatio(1.08, contentMode: .fit)
                            }
                        }
                    }
                    .calendarZoomFrame(.grid, in: zoomFrames)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("calendar.month.grid")

                    monthLegendBar
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Paper.line).frame(width: 1)
            dayQuickLookDrawer
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.month")
    }

    private var monthHeaderBar: some View {
        let title = Text(CalendarBrowseBuilder.monthTitle(for: activeMonth, calendar: calendar))
            .font(PaperType.title).foregroundStyle(Paper.ink)
            .accessibilityIdentifier("calendar.month.title")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                title.lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                monthHeaderControls
            }
            VStack(alignment: .leading, spacing: 8) {
                title.lineLimit(1).minimumScaleFactor(0.85)
                HStack(spacing: 6) { monthHeaderControls }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var monthHeaderControls: some View {
        iconPill("chevron.left", label: String(localized: "Previous month"), id: "calendar.month.prev") {
            if let next = activeMonth.shifted(byMonths: -1) { jumpToMonth(next) }
        }
        navPill(String(localized: "Today", table: "MainWindow"), icon: nil, leading: true, id: "calendar.month.today") {
            jumpToMonth(CalendarYearMonth(date: .now, calendar: calendar))
        }
        iconPill("chevron.right", label: String(localized: "Next month"), id: "calendar.month.next") {
            if let next = activeMonth.shifted(byMonths: 1) { jumpToMonth(next) }
        }
        if policy.showsYearOverview {
            accentPill(String(localized: "Through the Year", table: "MainWindow"), trailingChevron: true, id: "calendar.year.open") {
                showingYearOverview = true
            }
            .calendarZoomFrame(.toYear, in: zoomFrames)
        }
    }

    private var monthLegendBar: some View {
        let me = legendItem(.me, String(localized: "Written by me", table: "MainWindow"))
        let partner = legendItem(.partner, String(localized: "Written by partner", table: "MainWindow"))
        let both = legendItem(.both, String(localized: "Both wrote", table: "MainWindow"))
        let hint = Text(String(localized: "Click any day to browse its photos and memories.", table: "MainWindow"))
            .font(.caption).foregroundStyle(Paper.muted)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { me; partner; both; Spacer(minLength: 4); hint.lineLimit(1).fixedSize(horizontal: true, vertical: false) }
            VStack(alignment: .leading, spacing: 6) { HStack(spacing: 10) { me; partner; both }; hint.fixedSize(horizontal: false, vertical: true) }
            VStack(alignment: .leading, spacing: 6) { HStack(spacing: 10) { me; partner }; both; hint.fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
        .overlay(alignment: .top) { Rectangle().fill(Paper.line).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.month.legend")
    }

    private func legendItem(_ dot: CalendarDayDotStyle, _ label: String) -> some View {
        HStack(spacing: 5) {
            CalendarDotBadge(style: dot, size: 9, ringed: false)
            Text(label).font(.caption).foregroundStyle(Paper.muted).lineLimit(1).fixedSize(horizontal: true, vertical: false)
        }
    }

    // MARK: - Day Quick Look Drawer

    private var dayQuickLookDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let day = selectedDay {
                let entries = CalendarBrowseBuilder.dayMemoryEntries(for: day, memories: memories, dayMemories: dayMemories, limit: policy.maxDrawerMemories)
                let countText = String(localized: "\(day.photoCount) photos")
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Day overview", table: "MainWindow")).font(.caption.weight(.semibold)).foregroundStyle(Paper.muted)
                    Text(CalendarBrowseBuilder.dayHeading(for: day.dayKey, calendar: calendar))
                        .font(PaperType.heading).foregroundStyle(Paper.ink)
                        .accessibilityIdentifier("calendar.drawer.date")
                    Text(day.primaryPlaceName.map { "\($0) · \(countText)" } ?? countText)
                        .font(.caption.monospacedDigit()).foregroundStyle(Paper.muted).lineLimit(1)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
                            ForEach(Array(day.photoIDs.prefix(policy.maxDrawerPreviewPhotos).enumerated()), id: \.element) { index, photoID in
                                if let item = itemByID[photoID] ?? store.liveItem(id: photoID) {
                                    Button { onOpenViewer(photoID, day.photoIDs) } label: {
                                        ThumbnailView(item: item, width: 240, height: 180, preferBestCached: true)
                                            .aspectRatio(4 / 3, contentMode: .fit)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(String(localized: "Photo \(index + 1) of \(day.photoCount)"))
                                    .accessibilityIdentifier("calendar.drawer.photo.\(photoID)")
                                }
                            }
                        }
                        if entries.isEmpty {
                            Text(String(localized: "No memories written for this day yet.", table: "MainWindow"))
                                .font(PaperType.comment).foregroundStyle(Paper.muted)
                                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
                        } else {
                            ForEach(entries) { entry in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 5) {
                                        Circle().fill(entry.isOwn ? Paper.accent : Paper.partner).frame(width: 7, height: 7).accessibilityHidden(true)
                                        Text(entry.authorName).font(.caption.weight(.semibold)).foregroundStyle(entry.isOwn ? Paper.accent : Paper.partner)
                                    }
                                    Text(entry.text).font(PaperType.comment).foregroundStyle(Paper.ink).fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous))
                            }
                        }
                    }
                }

                if let firstID = day.photoIDs.first {
                    Button { onOpenViewer(firstID, day.photoIDs) } label: {
                        Text(String(localized: "Browse \(day.photoCount) photos from this day", table: "MainWindow"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .accessibilityIdentifier("calendar.drawer.open")
                }
            } else {
                Spacer()
                Text(String(localized: "Click any day to browse its photos and memories.", table: "MainWindow"))
                    .font(.callout).foregroundStyle(Paper.muted).multilineTextAlignment(.center).frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .padding(16).frame(width: policy.drawerWidth).frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Paper.raised)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.drawer")
    }

    // MARK: - Through the Year (四季时光)

    private var yearOverviewContent: some View {
        let yearSummary = snapshot.index.yearSummary(year: activeMonth.year)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(String(activeMonth.year)) \(String(localized: "Through the Year", table: "MainWindow"))")
                            .font(PaperType.title).foregroundStyle(Paper.ink)
                            .accessibilityIdentifier("calendar.year.title")
                        Text("\(String(localized: "\(yearSummary.photoCount) photos")) · \(String(localized: "\(yearSummary.writtenMemoryCount) memories"))")
                            .font(.caption.monospacedDigit()).foregroundStyle(Paper.muted)
                    }
                    Spacer(minLength: 8)
                    navPill(String(activeMonth.year - 1), icon: "chevron.left", leading: true, id: "calendar.year.prev") {
                        if let next = CalendarYearMonth(year: activeMonth.year - 1, month: activeMonth.month) { jumpToMonth(next) }
                    }
                    accentPill(
                        String(localized: "Back to \(CalendarBrowseBuilder.shortMonthTitle(for: activeMonth, calendar: calendar))", table: "MainWindow"),
                        trailingChevron: false, id: "calendar.year.back"
                    ) {
                        showingYearOverview = false
                    }
                    .calendarZoomFrame(.toMonth, in: zoomFrames)
                    navPill(String(activeMonth.year + 1), icon: "chevron.right", leading: false, id: "calendar.year.next") {
                        if let next = CalendarYearMonth(year: activeMonth.year + 1, month: activeMonth.month) { jumpToMonth(next) }
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 185, maximum: 260), spacing: 12)], spacing: 12) {
                    ForEach(yearSummary.months) { month in
                        Button {
                            guard !zoomFrames.isMoving else { return }
                            jumpToMonth(month.yearMonth)
                            showingYearOverview = false
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(CalendarBrowseBuilder.shortMonthTitle(for: month.yearMonth, calendar: calendar))
                                        .font(PaperType.heading).foregroundStyle(Paper.ink)
                                    Spacer(minLength: 4)
                                    Text(String(localized: "\(month.photoCount) photos")).font(.caption.monospacedDigit()).foregroundStyle(Paper.muted)
                                }
                                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 4) {
                                    ForEach(Array(month.dayTones().enumerated()), id: \.offset) { _, tone in
                                        RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous)
                                            .fill(CalendarBrowseBuilder.seasonToneColor(for: tone))
                                            .aspectRatio(1, contentMode: .fit)
                                    }
                                }
                                .calendarZoomFrame(.tones(month.id), in: zoomFrames, active: month.yearMonth == activeMonth)
                                .accessibilityHidden(true)
                            }
                            .paperCard(selected: month.yearMonth == activeMonth)
                            .calendarZoomFrame(.card(month.id), in: zoomFrames, active: month.yearMonth == activeMonth)
                            .contentShape(RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("calendar.year.month.\(month.yearMonth.month)")
                    }
                }
                .scrollTargetLayout()

                HStack(spacing: 12) {
                    Text(String(localized: "Click any month to look back.", table: "MainWindow")).font(.caption).foregroundStyle(Paper.muted)
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        Text(String(localized: "Light", table: "MainWindow")).font(.caption).foregroundStyle(Paper.muted)
                        ForEach(SeasonToneLevel.allCases, id: \.rawValue) { tone in
                            RoundedRectangle(cornerRadius: PaperRadius.mark, style: .continuous)
                                .fill(CalendarBrowseBuilder.seasonToneColor(for: tone))
                                .frame(width: 10, height: 10)
                        }
                        Text(String(localized: "Rich", table: "MainWindow")).font(.caption).foregroundStyle(Paper.muted)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityHidden(true)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Paper.raised, in: RoundedRectangle(cornerRadius: PaperRadius.card, style: .continuous))
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
        .scrollPosition($yearPosition)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("calendar.year")
    }

    private func iconPill(_ icon: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
        return Button(action: action) {
            Image(systemName: icon).font(.caption.weight(.semibold)).foregroundStyle(Paper.ink)
                .frame(width: 28, height: 28).background(Paper.raised, in: shape)
                .shadow(color: Paper.shadow.opacity(0.06), radius: 2, y: 1).contentShape(shape)
        }
        .buttonStyle(.plain).help(label).accessibilityLabel(label).accessibilityIdentifier(id)
    }

    private func navPill(_ title: String, icon: String?, leading: Bool, id: String, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 4) {
                if let icon, leading { Image(systemName: icon).font(.caption2.weight(.semibold)).accessibilityHidden(true) }
                Text(title).font(.callout).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                if let icon, !leading { Image(systemName: icon).font(.caption2.weight(.semibold)).accessibilityHidden(true) }
            }
            .foregroundStyle(Paper.ink).padding(.horizontal, 10).padding(.vertical, 6)
            .background(Paper.raised, in: shape).shadow(color: Paper.shadow.opacity(0.06), radius: 2, y: 1).contentShape(shape)
        }
        .buttonStyle(.plain).accessibilityIdentifier(id)
    }

    private func accentPill(_ title: String, trailingChevron: Bool, id: String, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.control, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 4) {
                Text(title).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                if trailingChevron { Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).accessibilityHidden(true) }
            }
            .font(.callout.weight(.semibold)).foregroundStyle(Paper.accent)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Paper.accent.opacity(0.10), in: shape).contentShape(shape)
        }
        .buttonStyle(.plain).accessibilityIdentifier(id)
    }

    private func jumpToMonth(_ target: CalendarYearMonth) {
        shownMonth = target
        selectedDayKey = snapshot.index.monthSummary(for: target).defaultSelectedDayKey(today: CalendarDayKey(date: .now, calendar: calendar))
    }
}

private struct CalendarDayTile: View {
    let cell: CalendarDayCellModel
    let coverItem: MediaItem?
    let isSelected: Bool
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaperRadius.group, style: .continuous)
        Button(action: action) {
            ZStack {
                if cell.hasPhotos, let coverItem {
                    ThumbnailView(item: coverItem, width: 240, height: 220, preferBestCached: true).clipShape(shape)
                } else {
                    shape.fill(Paper.well)
                }
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        if let num = cell.dayNumber {
                            Text("\(num)")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(cell.hasPhotos ? Color.white : Paper.muted)
                                .padding(.horizontal, cell.hasPhotos ? 6 : 0).padding(.vertical, cell.hasPhotos ? 1 : 0)
                                .background { if cell.hasPhotos { Capsule().fill(Paper.shadow.opacity(0.45)) } }
                        }
                    }
                    Spacer(minLength: 0)
                    if cell.hasPhotos {
                        HStack(alignment: .bottom) {
                            if cell.dotStyle != .none { CalendarDotBadge(style: cell.dotStyle, size: 11, ringed: true) }
                            Spacer(minLength: 0)
                            Text("\(cell.photoCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Color.white)
                                .shadow(color: Paper.shadow.opacity(0.65), radius: 2, y: 1)
                        }
                    }
                }
                .padding(6)
            }
            .aspectRatio(1.08, contentMode: .fit)
            .overlay { if isSelected { shape.strokeBorder(Paper.accent, lineWidth: 2.5) } }
            .shadow(color: Paper.shadow.opacity(isSelected ? 0.16 : (cell.hasPhotos ? 0.08 : 0)), radius: isSelected ? 8 : 4, y: 2)
            .contentShape(shape)
        }
        .buttonStyle(.plain).disabled(!cell.hasPhotos)
        .accessibilityLabel(accessibilityLabel).accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("calendar.day.\(cell.id)")
    }
}

private struct CalendarDotBadge: View {
    let style: CalendarDayDotStyle
    let size: CGFloat
    let ringed: Bool

    var body: some View {
        Group {
            switch style {
            case .me: Circle().fill(Paper.accent)
            case .partner: Circle().fill(Paper.partner)
            case .both: HStack(spacing: 0) { Paper.accent; Paper.partner }.clipShape(Circle())
            case .none: Color.clear
            }
        }
        .frame(width: size, height: size)
        .overlay { if ringed { Circle().strokeBorder(Paper.printPaper, lineWidth: 1.5) } }
        .shadow(color: Paper.shadow.opacity(ringed ? 0.28 : 0), radius: 2, y: 1)
        .accessibilityHidden(true)
    }
}
