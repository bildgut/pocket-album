import Observation
import SwiftUI

/// Ein Abschnitt für den ``PhoneDateScroller`` (ein Tag im Feed oder ein Monat im Album).
struct PhoneDateScrollerSection: Equatable, Sendable {
    let id: String
    let bucket: String
    /// Kachel-IDs strikt über `eintrag.id`, niemals `flachIndex`.
    let assetIds: [String]

    var count: Int { assetIds.count }
}

/// Zielposition beim Scrubben oder bei VoiceOver-Sprüngen.
struct PhoneDateScrollerScrollTarget: Equatable, Sendable {
    let tileId: String
    let y: Double
    let anchor: UnitPoint
}

/// Reine Mathematik, Schwellwerte und Schalterlogik des ``PhoneDateScroller``.
enum PhoneDateScrollerMetrics {
    static let showsDateScrollerKey = "grid.showsDateScroller"
    static let screensThreshold: CGFloat = 4.0
    static let autoHideDelay: Duration = .seconds(1.5)
    static let pillHeight: CGFloat = 34
    static let stripWidth: CGFloat = 52
    static let yearSpacing: Double = 24.0
    static let defaultDayHeaderHeight: CGFloat = 29

    static func isEnabled(defaults: UserDefaults = AppEnvironment.defaults) -> Bool {
        guard defaults.object(forKey: showsDateScrollerKey) != nil else { return true }
        return defaults.bool(forKey: showsDateScrollerKey)
    }

    /// Erst ab mehr als 4 Bildschirmhöhen Inhalt sichtbar.
    static func meetsContentThreshold(contentHeight: CGFloat, viewportHeight: CGFloat) -> Bool {
        guard contentHeight.isFinite, viewportHeight.isFinite, viewportHeight > 0 else { return false }
        return contentHeight > screensThreshold * viewportHeight
    }

    /// Verlangsamung bei Linksversatz: 1,0× bis 60 pt, 0,5× über 60 pt, 0,25× über 120 pt.
    static func scrubSpeed(leftwardOffset: CGFloat) -> Double {
        guard leftwardOffset.isFinite else { return 1.0 }
        if leftwardOffset > 120 { return 0.25 }
        if leftwardOffset > 60 { return 0.5 }
        return 1.0
    }

    static func monthKey(for bucket: String) -> String? {
        guard DateRail.isMonth(bucket), bucket.count >= 7 else { return nil }
        return String(bucket.prefix(7))
    }

    private static let titleCache = MonthTitleCache()

    static func monthTitle(for bucket: String, locale: Locale = .current) -> String {
        guard let prefixKey = monthKey(for: bucket) else { return bucket }
        let cacheKey = "\(locale.identifier)|\(prefixKey)"
        if let cached = titleCache.value(for: cacheKey) {
            return cached
        }
        let parts = prefixKey.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              (1...12).contains(month),
              let formatted = PhotoFeedGrouping.formatiere(
                  jahr: year,
                  monat: month,
                  tag: 1,
                  vorlage: "MMMy",
                  sprache: locale
              ) else {
            return bucket
        }
        titleCache.set(formatted, for: cacheKey)
        return formatted
    }

    private final class MonthTitleCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: String] = [:]

        func value(for key: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            return entries[key]
        }

        func set(_ value: String, for key: String) {
            lock.lock(); defer { lock.unlock() }
            entries[key] = value
        }
    }

    /// Gruppiert geordnete Album-Einträge nach Monat, sofern alle Einträge gültig datiert
    /// und streng monoton (ab- oder aufsteigend) sortiert sind.
    static func albumSections(from assets: [(id: String, dateString: String?)]) -> [PhoneDateScrollerSection] {
        guard !assets.isEmpty else { return [] }
        var grouped: [(ym: String, ids: [String])] = []
        var seenMonths = Set<String>()

        for entry in assets {
            guard let raw = entry.dateString,
                  raw.count >= 7,
                  let ym = monthKey(for: String(raw.prefix(7))) else {
                return []
            }
            if let last = grouped.last, last.ym == ym {
                grouped[grouped.count - 1].ids.append(entry.id)
            } else {
                guard seenMonths.insert(ym).inserted else {
                    return []
                }
                grouped.append((ym: ym, ids: [entry.id]))
            }
        }

        if grouped.count >= 2 {
            let ascending = grouped.first!.ym < grouped.last!.ym
            for index in 1..<grouped.count {
                let prev = grouped[index - 1].ym
                let curr = grouped[index].ym
                if ascending ? (prev >= curr) : (prev <= curr) {
                    return []
                }
            }
        }

        return grouped.map { item in
            let bucket = "\(item.ym)-01"
            return PhoneDateScrollerSection(id: bucket, bucket: bucket, assetIds: item.ids)
        }
    }
}

/// Kompakter Snapshot der SwiftUI-`ScrollGeometry` für `PhoneDateScroller` und Grid-Seiten.
struct PhoneScrollMetrics: Equatable, Sendable {
    var offsetY: CGFloat
    var viewportHeight: CGFloat
    var width: CGFloat
}

/// Beobachtet Scroll-Metriken ausschließlich für den isolierten ``PhoneDateScrollerOverlay``-
/// Leaf-View, damit Scroll-Frame-Updates niemals `ScrollView` oder `LazyVGrid` invalidieren.
@Observable @MainActor
final class PhoneScrollObserver {
    var metrics = PhoneScrollMetrics(offsetY: 0, viewportHeight: 0, width: 0)
    var isScrolling = false
    var viewportMinY: CGFloat = 0
    var dayHeaderHeight: CGFloat = PhoneDateScrollerMetrics.defaultDayHeaderHeight
}

/// Gecachte `DateRail`-Berechnung samt O(1)-Asset-Index für den ``PhoneDateScroller``.
///
/// Bewusst nicht `@Observable`, weil `rail(...)` während `View.body` aufgerufen wird
/// und reine Memoization-Felder aktualisiert, ohne SwiftUI-Redraws auszulösen.
@MainActor
final class PhoneDateScrollerModel {
    private var cacheKey: Int?
    private var cachedRail: DateRail?
    private var indexByAssetId: [String: (section: Int, item: Int)] = [:]

    func rail(
        sections: [PhoneDateScrollerSection],
        sectionsRevision: Int? = nil,
        columns: Int,
        rowHeight: CGFloat,
        headerHeight: CGFloat,
        viewportHeight: CGFloat,
        flows: Bool,
        enabled: Bool
    ) -> DateRail? {
        guard enabled, viewportHeight > 0, !sections.isEmpty else { return nil }

        var hasher = Hasher()
        if let sectionsRevision {
            hasher.combine(sectionsRevision)
            hasher.combine(sections.count)
        } else {
            for section in sections {
                hasher.combine(section.bucket)
                hasher.combine(section.count)
            }
        }
        hasher.combine(columns)
        hasher.combine(Double(rowHeight))
        hasher.combine(Double(headerHeight))
        hasher.combine(Double(viewportHeight))
        hasher.combine(flows)
        let newKey = hasher.finalize()

        if newKey != cacheKey {
            cacheKey = newKey
            let months = sections.map { RailMonth(bucket: $0.bucket, count: $0.count) }
            let shape = RailShape(
                columns: max(1, columns),
                rowHeight: Double(rowHeight),
                headerHeight: Double(headerHeight),
                viewport: Double(viewportHeight),
                flows: flows
            )
            cachedRail = DateRail(months: months, shape: shape)

            var map: [String: (section: Int, item: Int)] = [:]
            for (sIdx, section) in sections.enumerated() {
                for (iIdx, id) in section.assetIds.enumerated() {
                    map[id] = (sIdx, iIdx)
                }
            }
            indexByAssetId = map
        }

        guard let rail = cachedRail,
              PhoneDateScrollerMetrics.meetsContentThreshold(
                  contentHeight: CGFloat(rail.height),
                  viewportHeight: viewportHeight
              ) else {
            return nil
        }
        return rail
    }

    func target(
        for fraction: Double,
        in rail: DateRail,
        sections: [PhoneDateScrollerSection],
        columns: Int
    ) -> PhoneDateScrollerScrollTarget? {
        guard let place = rail.placeAt(fraction: fraction),
              sections.indices.contains(place.month) else {
            return nil
        }
        let ids = sections[place.month].assetIds
        guard !ids.isEmpty else { return nil }
        let safeCols = max(1, columns)
        let itemIndex = place.row.map { min(max(0, $0 * safeCols), ids.count - 1) } ?? 0
        let tileId = ids[itemIndex]
        return PhoneDateScrollerScrollTarget(
            tileId: tileId,
            y: rail.yOf(place: place),
            anchor: .top
        )
    }

    func fraction(
        forTopAssetId assetId: String?,
        in rail: DateRail,
        columns: Int,
        fallbackScrollY: CGFloat
    ) -> Double {
        if let assetId, let pos = indexByAssetId[assetId] {
            let row = pos.item / max(1, columns)
            return rail.fractionOf(place: RailPlace(month: pos.section, row: row, offset: 0))
        }
        return rail.fractionAt(y: Double(max(0, fallbackScrollY)))
    }

    func stepMonth(
        direction: Int,
        in rail: DateRail,
        sections: [PhoneDateScrollerSection],
        from fraction: Double
    ) -> Double? {
        guard let current = rail.monthAt(fraction: fraction),
              sections.indices.contains(current) else {
            return nil
        }
        let currentYM = PhoneDateScrollerMetrics.monthKey(for: sections[current].bucket)
        var targetIndex = current + direction
        while sections.indices.contains(targetIndex) {
            let targetYM = PhoneDateScrollerMetrics.monthKey(for: sections[targetIndex].bucket)
            if targetYM != currentYM {
                let startFraction = rail.fractionOf(place: RailPlace(month: targetIndex, row: nil, offset: 0))
                if rail.monthAt(fraction: startFraction) != current {
                    return startFraction
                }
            }
            targetIndex += direction
        }
        return nil
    }
}

/// Isolierte Overlay-Hülle für `PhoneDateScroller`, damit `PhoneScrollObserver`-Updates
/// auf diese Leaf-View begrenzt bleiben und niemals das Grid darunter neu auswerten.
struct PhoneDateScrollerOverlay: View {
    var scrollObserver: PhoneScrollObserver
    let sections: [PhoneDateScrollerSection]
    var sectionsRevision: Int? = nil
    let columns: Int
    var headerHeightOverride: CGFloat? = nil
    let flows: Bool
    var zoomSources: PhoneViewerZoomSources? = nil
    var hostBounds: CGRect = .zero
    let onJump: (PhoneDateScrollerScrollTarget) -> Void

    var body: some View {
        let metrics = scrollObserver.metrics
        PhoneDateScroller(
            sections: sections,
            sectionsRevision: sectionsRevision,
            columns: columns,
            gridWidth: metrics.width,
            headerHeight: headerHeightOverride ?? scrollObserver.dayHeaderHeight,
            flows: flows,
            scrollOffsetY: metrics.offsetY,
            viewportHeight: metrics.viewportHeight,
            isScrolling: scrollObserver.isScrolling,
            zoomSources: zoomSources,
            hostBounds: hostBounds,
            topInsetForVisibleCheck: max(0, scrollObserver.viewportMinY - hostBounds.minY),
            onJump: onJump
        )
    }
}

/// Layout-treue Liquid-Glass-Pille am rechten Rand langer Zeitachsen- und Albumraster.
struct PhoneDateScroller: View {
    let sections: [PhoneDateScrollerSection]
    var sectionsRevision: Int? = nil
    let columns: Int
    let gridWidth: CGFloat
    let headerHeight: CGFloat
    let flows: Bool
    let scrollOffsetY: CGFloat
    let viewportHeight: CGFloat
    let isScrolling: Bool
    var zoomSources: PhoneViewerZoomSources? = nil
    var hostBounds: CGRect = .zero
    var topInsetForVisibleCheck: CGFloat = 0
    let onJump: (PhoneDateScrollerScrollTarget) -> Void

    @AppStorage(PhoneDateScrollerMetrics.showsDateScrollerKey, store: AppEnvironment.defaults)
    private var showsDateScroller = true

    @State private var model = PhoneDateScrollerModel()
    @State private var hold: Hold?
    @State private var visible = false
    @State private var lastTargetTileId: String?
    @State private var accessibilityStepTrigger = 0

    private struct Hold: Equatable {
        var fraction: Double
        var finger: CGPoint
        var startX: CGFloat
    }

    private struct FeedbackTrigger: Equatable {
        var bucket: String?
        var stepCount: Int
    }

    private static let nowText = String(localized: "Now")
    private static let accessibilityLabelText = String(localized: "Date Scroller")

    var body: some View {
        let rowHeight = PhoneRasterSpalten.rowPitch(width: gridWidth, columns: columns, spacing: 2)
        if let rail = model.rail(
            sections: sections,
            sectionsRevision: sectionsRevision,
            columns: columns,
            rowHeight: rowHeight,
            headerHeight: headerHeight,
            viewportHeight: viewportHeight,
            flows: flows,
            enabled: showsDateScroller
        ) {
            GeometryReader { geometry in
                let top: CGFloat = 8
                let travel = max(0, geometry.size.height - PhoneDateScrollerMetrics.pillHeight - 16)
                let topAssetId = zoomSources?.topmostVisibleAssetId(
                    in: hostBounds,
                    topInset: topInsetForVisibleCheck
                )
                let fraction = hold?.fraction ?? model.fraction(
                    forTopAssetId: topAssetId,
                    in: rail,
                    columns: columns,
                    fallbackScrollY: scrollOffsetY
                )
                let monthIndex = rail.monthAt(fraction: fraction)
                let activeBucket = monthIndex.flatMap { sections.indices.contains($0) ? sections[$0].bucket : nil }
                let monthKey = activeBucket.flatMap { PhoneDateScrollerMetrics.monthKey(for: $0) }
                let title = activeBucket.map { PhoneDateScrollerMetrics.monthTitle(for: $0) } ?? ""
                let feedback = FeedbackTrigger(
                    bucket: hold == nil ? nil : monthKey,
                    stepCount: accessibilityStepTrigger
                )

                ZStack(alignment: .topTrailing) {
                    ZStack {
                        if hold != nil {
                            yearsStrip(rail: rail, travel: travel)
                                .transition(.opacity)
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: hold != nil)
                    .offset(y: top)

                    pill(title: title, isHolding: hold != nil)
                        .gesture(dragGesture(rail: rail, travel: travel, currentFraction: fraction))
                        .offset(y: top + travel * fraction)
                        .opacity(visible ? 1 : 0)
                        .allowsHitTesting(visible)
                        .sensoryFeedback(.selection, trigger: feedback) { oldValue, newValue in
                            let crossedMonth = oldValue.bucket != nil
                                && newValue.bucket != nil
                                && oldValue.bucket != newValue.bucket
                            let stepped = oldValue.stepCount != newValue.stepCount
                            return crossedMonth || stepped
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Self.accessibilityLabelText)
                        .accessibilityValue(title)
                        .accessibilityAdjustableAction { direction in
                            let delta = direction == .increment ? 1 : -1
                            guard let nextFraction = model.stepMonth(
                                direction: delta,
                                in: rail,
                                sections: sections,
                                from: fraction
                            ) else { return }
                            lastTargetTileId = nil
                            jump(to: nextFraction, rail: rail)
                            accessibilityStepTrigger &+= 1
                        }
                }
                .padding(.trailing, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
            .animation(.easeOut(duration: 0.2), value: visible)
            .task(id: isScrolling || hold != nil) {
                if isScrolling || hold != nil {
                    visible = true
                    return
                }
                try? await Task.sleep(for: PhoneDateScrollerMetrics.autoHideDelay)
                if !Task.isCancelled {
                    visible = false
                }
            }
        }
    }

    private func pill(title: String, isHolding: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
            Text(verbatim: title)
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(height: PhoneDateScrollerMetrics.pillHeight)
        .fixedSize()
        .glassEffect(.regular, in: .capsule)
        .contentShape(.capsule)
        .scaleEffect(isHolding ? 1.08 : 1.0, anchor: .trailing)
        .animation(.easeOut(duration: 0.15), value: isHolding)
    }

    private func yearsStrip(rail: DateRail, travel: CGFloat) -> some View {
        let marks = rail.yearMarks(length: Double(travel), spacing: PhoneDateScrollerMetrics.yearSpacing)
        return ZStack(alignment: .top) {
            ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                Text(verbatim: mark.now ? Self.nowText : String(mark.year))
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(
                        width: PhoneDateScrollerMetrics.stripWidth,
                        height: PhoneDateScrollerMetrics.pillHeight
                    )
                    .offset(y: travel * mark.fraction)
            }
        }
        .frame(
            width: PhoneDateScrollerMetrics.stripWidth,
            height: travel + PhoneDateScrollerMetrics.pillHeight,
            alignment: .top
        )
        .glassEffect(.regular, in: .capsule)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func dragGesture(rail: DateRail, travel: CGFloat, currentFraction: Double) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                var held = hold ?? Hold(
                    fraction: currentFraction,
                    finger: value.startLocation,
                    startX: value.startLocation.x
                )
                let leftward = held.startX - value.location.x
                let speed = PhoneDateScrollerMetrics.scrubSpeed(leftwardOffset: leftward)
                let moved = travel > 0 ? Double((value.location.y - held.finger.y) / travel) * speed : 0
                held.fraction = min(1.0, max(0.0, held.fraction + moved))
                held.finger = value.location
                hold = held
                jump(to: held.fraction, rail: rail)
            }
            .onEnded { _ in
                hold = nil
                lastTargetTileId = nil
            }
    }

    private func jump(to fraction: Double, rail: DateRail) {
        guard let target = model.target(for: fraction, in: rail, sections: sections, columns: columns) else {
            return
        }
        guard target.tileId != lastTargetTileId else { return }
        lastTargetTileId = target.tileId
        onJump(target)
    }
}
