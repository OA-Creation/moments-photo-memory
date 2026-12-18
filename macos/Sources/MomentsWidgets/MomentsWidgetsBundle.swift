import MomentsCore
import SwiftUI
import WidgetKit

@main
struct MomentsWidgetsBundle: WidgetBundle {
    var body: some Widget {
        OnThisDayWidget()
        PartnerLatestWidget()
    }
}

struct OnThisDayWidget: Widget {
    let kind = WidgetKind.onThisDay

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: OnThisDayTimelineProvider()) { entry in
            OnThisDayWidgetView(entry: entry)
        }
        .configurationDisplayName(String(localized: "On This Day"))
        .description(String(localized: "A quiet memory from past years on this day."))
        .supportedFamilies(supportedWidgetFamilies)
        .contentMarginsDisabled()
    }
}

struct PartnerLatestWidget: Widget {
    let kind = WidgetKind.partnerLatest

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: PartnerLatestTimelineProvider()) { entry in
            PartnerLatestWidgetView(entry: entry)
        }
        .configurationDisplayName(String(localized: "Latest from Your Partner"))
        .description(String(localized: "See the latest moment your partner wrote."))
        .supportedFamilies(supportedWidgetFamilies)
        .contentMarginsDisabled()
    }
}

private var supportedWidgetFamilies: [WidgetFamily] {
    #if os(iOS)
    return [.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular, .accessoryCircular]
    #else
    return [.systemSmall, .systemMedium, .systemLarge]
    #endif
}
