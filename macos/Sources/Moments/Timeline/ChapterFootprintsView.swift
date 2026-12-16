import MomentsCore
import SwiftUI

/// Where the chapters happened: one stamp per chapter that has places, on a
/// small drawn map over the cards. A stamp opens its chapter; clicking the map
/// or the top-right "Expand Map" pill opens the full footprints map.
struct ChapterFootprints: View {
    let trips: [TimelineTrip]
    let onOpen: (TimelineTrip) -> Void
    @Environment(SelectionModel.self) private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringExpand = false

    static let inset = CGSize(width: 34, height: 26)
    /// More stamps than this would only cover each other.
    static let limit = 40

    private struct Mark: Identifiable {
        let id: String
        let trip: TimelineTrip
        let stop: TripRouteStop
    }

    /// One stamp per chapter, at the middle of its places, newest first.
    private var marks: [Mark] {
        var result: [Mark] = []
        for trip in trips where !trip.isUnsorted {
            let stops: [TripRouteStop] = trip.routeStops
            guard !stops.isEmpty else { continue }
            let latitude: Double = stops.map(\.latitude).reduce(0, +) / Double(stops.count)
            let longitude: Double = stops.map(\.longitude).reduce(0, +) / Double(stops.count)
            result.append(Mark(id: trip.id, trip: trip, stop: TripRouteStop(name: TripText.name(trip), latitude: latitude, longitude: longitude)))
            if result.count == Self.limit { break }
        }
        return result
    }

    var body: some View {
        let marks: [Mark] = self.marks
        if !marks.isEmpty {
            let stops: [TripRouteStop] = marks.map(\.stop)
            MapZoomButton {
                selection.showMap(title: String(localized: "Map"), itemIDs: nil)
            } label: {
                TripRouteMap(stops: stops, showsRoute: false, inset: Self.inset, showsCompass: false)
                    .frame(maxWidth: 880)
                    .frame(height: 150)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Open the map"))
            .accessibilityLabel(String(localized: "Open the map"))
            .accessibilityIdentifier("trips.footprints")
            .overlay {
                GeometryReader { proxy in
                    let box = CGRect(origin: .zero, size: proxy.size).insetBy(dx: Self.inset.width, dy: Self.inset.height)
                    let points: [CGPoint] = TripRouteMap.layout(stops, in: box)
                    ForEach(Array(marks.enumerated()), id: \.element.id) { index, mark in
                        Button { onOpen(mark.trip) } label: {
                            Color.clear
                                .frame(width: 22, height: 22)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(mark.stop.name)
                        .accessibilityLabel(mark.stop.name)
                        .accessibilityIdentifier("trips.footprint.\(mark.id)")
                        .position(points[index])
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                MapZoomButton {
                    selection.showMap(title: String(localized: "Map"), itemIDs: nil)
                } label: {
                    HStack(spacing: 4) {
                        Text(String(localized: "Expand Map", table: "MainWindow"))
                        Image(systemName: "arrow.up.right")
                            .font(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Paper.accent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        isHoveringExpand ? Paper.wellHover : Paper.raised,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(Paper.accent.opacity(isHoveringExpand ? 0.55 : 0.32), lineWidth: 1)
                    )
                    .shadow(color: Paper.shadow.opacity(isHoveringExpand ? 0.16 : 0.10), radius: 6, y: 2)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(Motion.animation(Motion.quick, reduceMotion: reduceMotion)) {
                        isHoveringExpand = hovering
                    }
                }
                .help(String(localized: "Open the map"))
                .accessibilityIdentifier("trips.footprints.expand")
                .padding(10)
            }
        }
    }
}
