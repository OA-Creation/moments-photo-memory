import SwiftUI

/// A small drawn map of a trip: a simplified base map of the countries
/// around it, the cities as stamps where they lie, joined in visiting order
/// by a dashed, slightly curved line, like a route pencilled into a travel
/// journal. Stylized, not a street map: soft land on a paper sea, faint borders.
struct TripRouteMap: View, Equatable {
    let stops: [TripRouteStop]
    var outline: WorldOutline = .shared
    /// False for places that are not one journey (every chapter's place, the
    /// places a person was photographed): stamps only, no line joining them.
    var showsRoute = true
    /// Room kept around the stops; a miniature map keeps less.
    var inset = CGSize(width: 26, height: 24)
    /// Little north arrow in the top-right corner; hidden when an overlay control sits there.
    var showsCompass = true

    /// The smallest stretch of map shown, in degrees, so a short trip still
    /// shows its coast or border.
    static let minimumSpan = 3.0

    static func == (lhs: TripRouteMap, rhs: TripRouteMap) -> Bool {
        lhs.stops == rhs.stops
            && lhs.showsRoute == rhs.showsRoute
            && lhs.inset == rhs.inset
            && lhs.showsCompass == rhs.showsCompass
            && lhs.outline.rings.count == rhs.outline.rings.count
    }

    var body: some View {
        Canvas { context, size in
            let prepared = TripRouteMapCache.prepared(
                stops: stops,
                outline: outline,
                showsRoute: showsRoute,
                inset: inset,
                size: size
            ) { (name: String, maxWidth: CGFloat) -> CGSize in
                let label = context.resolve(
                    Text(name)
                        .font(.system(.caption, design: .rounded, weight: .medium))
                        .foregroundColor(Paper.ink)
                )
                return label.measure(in: CGSize(width: maxWidth, height: 20))
            }
            if let land = prepared.landPath {
                context.fill(land, with: .color(Paper.raised.opacity(0.92)))
                context.stroke(land, with: .color(Paper.rule.opacity(0.9)), style: StrokeStyle(lineWidth: 0.8, lineJoin: .round))
            }
            context.fill(prepared.dotsPath, with: .color(Paper.rule.opacity(0.7)))
            if showsCompass {
                context.fill(prepared.arrowPath, with: .color(Paper.muted.opacity(0.55)))
            }
            if let route = prepared.routePath {
                context.stroke(route, with: .color(Paper.accent.opacity(0.85)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [4, 4.5]))
            }
            if !prepared.accentFillPath.isEmpty {
                context.fill(prepared.accentFillPath, with: .color(Paper.accent))
            }
            if !prepared.raisedFillPath.isEmpty {
                context.fill(prepared.raisedFillPath, with: .color(Paper.raised))
            }
            if !prepared.ringPath.isEmpty {
                context.fill(prepared.ringPath, with: .color(Paper.raised))
                context.stroke(prepared.ringPath, with: .color(Paper.accent), lineWidth: 1.4)
            }
            if let pinPoint = prepared.endPinPoint {
                var pin = context.resolve(Image(systemName: "mappin"))
                pin.shading = .color(Paper.accent)
                context.draw(pin, at: CGPoint(x: pinPoint.x, y: pinPoint.y - 7))
            }
            for placed in prepared.placedLabels {
                let label = context.resolve(
                    Text(placed.name)
                        .font(.system(.caption, design: .rounded, weight: .medium))
                        .foregroundColor(Paper.ink)
                )
                context.draw(label, in: placed.rect)
            }
        }
        .background(Paper.well, in: RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: PaperRadius.photo, style: .continuous))
        .accessibilityElement()
        .accessibilityLabel(Text(stops.map(\.name).filter { !$0.isEmpty }.joined(separator: " → ")))
    }

    /// From longitude and latitude to the map: east–west shrunk by the
    /// latitude so distances look right, north up.
    struct Projection {
        let squeeze: Double
        let scale: Double
        let offsetX: Double
        let offsetY: Double

        func point(longitude: Double, latitude: Double) -> CGPoint {
            CGPoint(x: longitude * squeeze * scale + offsetX, y: -latitude * scale + offsetY)
        }

        /// The longitudes and latitudes the rectangle shows.
        func bounds(of rect: CGRect) -> (longitudes: ClosedRange<Double>, latitudes: ClosedRange<Double>) {
            let west = (rect.minX - offsetX) / scale / squeeze, east = (rect.maxX - offsetX) / scale / squeeze
            let north = -(rect.minY - offsetY) / scale, south = -(rect.maxY - offsetY) / scale
            return (min(west, east)...max(west, east), min(south, north)...max(south, north))
        }
    }

    /// Fits the stops to the box keeping their proportions, showing at least
    /// `minimumSpan` degrees. `nil` when several stops sit so close that a
    /// base map would only be one flat colour; they are spread out instead.
    static func projection(_ stops: [TripRouteStop], in rect: CGRect) -> Projection? {
        guard !stops.isEmpty else { return nil }
        let meanLatitude = stops.map(\.latitude).reduce(0, +) / Double(stops.count)
        let squeeze = max(cos(meanLatitude * .pi / 180), 0.2)
        let xs = stops.map { $0.longitude * squeeze }, ys = stops.map { -$0.latitude }
        let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
        let width = maxX - minX, height = maxY - minY
        if stops.count > 1, max(width, height) < 0.6 { return nil }
        let span = max(width, height, minimumSpan)
        let scale = min(rect.width / max(width, span * 0.6), rect.height / max(height, span * 0.6))
        return Projection(
            squeeze: squeeze,
            scale: scale,
            offsetX: rect.midX - (minX + width / 2) * scale,
            offsetY: rect.midY - (minY + height / 2) * scale
        )
    }

    /// Where each stop goes. Stops too close for a base map fan out over the box.
    static func layout(_ stops: [TripRouteStop], in rect: CGRect) -> [CGPoint] {
        guard !stops.isEmpty else { return [] }
        if let projection = projection(stops, in: rect) {
            return stops.map { projection.point(longitude: $0.longitude, latitude: $0.latitude) }
        }
        let meanLatitude = stops.map(\.latitude).reduce(0, +) / Double(stops.count)
        let squeeze = max(cos(meanLatitude * .pi / 180), 0.2)
        let raw = stops.map { CGPoint(x: $0.longitude * squeeze, y: -$0.latitude) }
        let minX = raw.map(\.x).min()!, maxX = raw.map(\.x).max()!
        let minY = raw.map(\.y).min()!, maxY = raw.map(\.y).max()!
        let width = maxX - minX, height = maxY - minY
        let span = max(width, height)
        guard span > 0.0005 else {
            // Everything in one spot: fan the stops out on a small arc.
            return stops.indices.map { index in
                let t = Double(index) / Double(max(stops.count - 1, 1))
                return CGPoint(x: rect.minX + rect.width * (0.2 + 0.6 * t), y: rect.midY + sin(t * .pi) * -rect.height * 0.2)
            }
        }
        let scale = min(rect.width / max(width, span * 0.25), rect.height / max(height, span * 0.25))
        let offsetX = rect.midX - (minX + width / 2) * scale
        let offsetY = rect.midY - (minY + height / 2) * scale
        return raw.map { CGPoint(x: $0.x * scale + offsetX, y: $0.y * scale + offsetY) }
    }

    /// Builds the land polygon path once for caching.
    fileprivate static func buildLandPath(outline: WorldOutline, projection: Projection, size: CGSize) -> Path {
        let view = CGRect(origin: .zero, size: size).insetBy(dx: -4, dy: -4)
        let bounds = projection.bounds(of: view)
        var land = Path()
        for ring in outline.rings(longitudes: bounds.longitudes, latitudes: bounds.latitudes) {
            guard let first = ring.points.first else { continue }
            land.move(to: projection.point(longitude: first.x, latitude: first.y))
            for point in ring.points.dropFirst() {
                land.addLine(to: projection.point(longitude: point.x, latitude: point.y))
            }
            land.closeSubpath()
        }
        return land
    }

    fileprivate static func buildPaperPaths(size: CGSize) -> (dots: Path, arrow: Path) {
        // A faint dot grid, like journal paper.
        var dots = Path()
        stride(from: 10.0, to: size.width, by: 14).forEach { x in
            stride(from: 10.0, to: size.height, by: 14).forEach { y in
                dots.addEllipse(in: CGRect(x: x - 0.6, y: y - 0.6, width: 1.2, height: 1.2))
            }
        }
        // A little north arrow in the corner.
        let north = CGPoint(x: size.width - 14, y: 15)
        var arrow = Path()
        arrow.move(to: CGPoint(x: north.x, y: north.y - 6))
        arrow.addLine(to: CGPoint(x: north.x + 3.5, y: north.y + 4))
        arrow.addLine(to: CGPoint(x: north.x, y: north.y + 2))
        arrow.addLine(to: CGPoint(x: north.x - 3.5, y: north.y + 4))
        arrow.closeSubpath()
        return (dots, arrow)
    }

    fileprivate static func buildRoutePath(points: [CGPoint]) -> Path? {
        guard points.count > 1 else { return nil }
        var path = Path()
        path.move(to: points[0])
        for index in 1..<points.count {
            let from = points[index - 1], to = points[index]
            let mid = CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
            let dx = to.x - from.x, dy = to.y - from.y
            // Bow each leg to alternating sides, like a hand-drawn line.
            let bend: CGFloat = index.isMultiple(of: 2) ? 0.18 : -0.18
            path.addQuadCurve(to: to, control: CGPoint(x: mid.x - dy * bend, y: mid.y + dx * bend))
        }
        return path
    }
}

/// Caches static vector paths and collision-resolved label rects for
/// `TripRouteMap` so switching to/from Chapters (`Chapters`, `Chapters again`,
/// `back to chapters`) reuses precomputed paths and avoids re-measuring and
/// re-resolving colliding labels on every redraw.
@MainActor
private enum TripRouteMapCache {
    struct PlacedLabel {
        let name: String
        let rect: CGRect
    }

    struct Prepared {
        let landPath: Path?
        let dotsPath: Path
        let arrowPath: Path
        let routePath: Path?
        let accentFillPath: Path
        let raisedFillPath: Path
        let ringPath: Path
        let endPinPoint: CGPoint?
        let placedLabels: [PlacedLabel]
    }

    private struct MapKey: Hashable {
        let stops: [TripRouteStop]
        let showsRoute: Bool
        let insetWidth: Int
        let insetHeight: Int
        let width: Int
        let height: Int
        let outlineRings: Int
    }

    private struct LabelKey: Hashable {
        let name: String
        let maxWidth: Int
    }

    private static var maps: [MapKey: Prepared] = [:]
    private static var mapOrder: [MapKey] = []
    private static let mapLimit = 64

    private static var paperCache: [CGSizeKey: (dots: Path, arrow: Path)] = [:]
    private static var labelSizes: [LabelKey: CGSize] = [:]
    private static let labelSizeLimit = 512

    private struct CGSizeKey: Hashable {
        let width: Int
        let height: Int
    }

    static func prepared(
        stops: [TripRouteStop],
        outline: WorldOutline,
        showsRoute: Bool,
        inset: CGSize,
        size: CGSize,
        measureLabel: (String, CGFloat) -> CGSize
    ) -> Prepared {
        let widthKey = Int((size.width * 2).rounded())
        let heightKey = Int((size.height * 2).rounded())
        let key = MapKey(
            stops: stops,
            showsRoute: showsRoute,
            insetWidth: Int((inset.width * 2).rounded()),
            insetHeight: Int((inset.height * 2).rounded()),
            width: widthKey,
            height: heightKey,
            outlineRings: outline.rings.count
        )
        if let cached = maps[key] {
            return cached
        }

        let box = CGRect(origin: .zero, size: size).insetBy(dx: inset.width, dy: inset.height)
        let projection = TripRouteMap.projection(stops, in: box)
        let points: [CGPoint]
        if let projection {
            points = stops.map { projection.point(longitude: $0.longitude, latitude: $0.latitude) }
        } else {
            points = TripRouteMap.layout(stops, in: box)
        }

        let landPath: Path? = projection.map { TripRouteMap.buildLandPath(outline: outline, projection: $0, size: size) }
        let sizeKey = CGSizeKey(width: widthKey, height: heightKey)
        let paper: (dots: Path, arrow: Path)
        if let cachedPaper = paperCache[sizeKey] {
            paper = cachedPaper
        } else {
            paper = TripRouteMap.buildPaperPaths(size: size)
            if paperCache.count >= 32 { paperCache.removeAll(keepingCapacity: true) }
            paperCache[sizeKey] = paper
        }
        let routePath: Path? = showsRoute ? TripRouteMap.buildRoutePath(points: points) : nil

        var accentFillPath = Path()
        var raisedFillPath = Path()
        var ringPath = Path()
        var endPinPoint: CGPoint?
        for (index, point) in points.enumerated() {
            let isEnd = showsRoute && index == points.count - 1 && points.count > 1
            if !showsRoute {
                accentFillPath.addEllipse(in: CGRect(x: point.x - 4.5, y: point.y - 4.5, width: 9, height: 9))
                raisedFillPath.addEllipse(in: CGRect(x: point.x - 1.8, y: point.y - 1.8, width: 3.6, height: 3.6))
            } else if index == 0 {
                accentFillPath.addEllipse(in: CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10))
                raisedFillPath.addEllipse(in: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4))
            } else if isEnd {
                endPinPoint = point
            } else {
                ringPath.addEllipse(in: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8))
            }
        }

        var placedLabels: [PlacedLabel] = []
        if !points.isEmpty {
            let labelled: Set<Int> = points.count <= 6 || !showsRoute ? Set(points.indices) : [0, points.count - 1]
            var placed: [CGRect] = points.map { CGRect(x: $0.x - 5, y: $0.y - 6, width: 10, height: 12) }
            let order = points.count > 1 ? [0, points.count - 1] + Array(1..<(points.count - 1)) : [0]
            let maxLabelWidth: CGFloat = max(20, size.width - 8)
            let maxWidthBucket = Int(maxLabelWidth.rounded())
            for index in order {
                let point = points[index]
                let isEnd = showsRoute && index == points.count - 1 && points.count > 1
                guard labelled.contains(index), index < stops.count, !stops[index].name.isEmpty else { continue }
                let name = stops[index].name
                let labelKey = LabelKey(name: name, maxWidth: maxWidthBucket)
                let measured: CGSize
                if let cachedSize = labelSizes[labelKey] {
                    measured = cachedSize
                } else {
                    measured = measureLabel(name, maxLabelWidth)
                    if labelSizes.count >= labelSizeLimit { labelSizes.removeAll(keepingCapacity: true) }
                    labelSizes[labelKey] = measured
                }
                let lift: CGFloat = isEnd ? 22 : 10
                let candidates = [
                    CGRect(x: point.x - measured.width / 2, y: point.y + 9, width: measured.width, height: measured.height),
                    CGRect(x: point.x - measured.width / 2, y: point.y - lift - measured.height, width: measured.width, height: measured.height),
                    CGRect(x: point.x + 9, y: point.y - measured.height / 2, width: measured.width, height: measured.height),
                    CGRect(x: point.x - 9 - measured.width, y: point.y - measured.height / 2, width: measured.width, height: measured.height),
                ].map { rect in
                    rect.offsetBy(
                        dx: min(max(0, 4 - rect.minX), size.width - 4 - rect.maxX),
                        dy: min(max(0, 4 - rect.minY), size.height - 4 - rect.maxY)
                    )
                }
                let others = placed.enumerated().filter { $0.offset != index }.map(\.element)
                guard let spot = candidates.first(where: { rect in !others.contains { $0.intersects(rect.insetBy(dx: -2, dy: -1)) } }) else { continue }
                placed.append(spot)
                placedLabels.append(PlacedLabel(name: name, rect: spot))
            }
        }

        let built = Prepared(
            landPath: landPath,
            dotsPath: paper.dots,
            arrowPath: paper.arrow,
            routePath: routePath,
            accentFillPath: accentFillPath,
            raisedFillPath: raisedFillPath,
            ringPath: ringPath,
            endPinPoint: endPinPoint,
            placedLabels: placedLabels
        )
        maps[key] = built
        mapOrder.append(key)
        if mapOrder.count > mapLimit {
            let evicted = mapOrder.removeFirst()
            maps[evicted] = nil
        }
        return built
    }
}
