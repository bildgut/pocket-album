import Foundation

/// A calendar month in a timeline grid: its bucket string (e.g. `"2024-03-01T00:00:00.000Z"` or
/// `"2024-03-01"`) and how many photos the grid shows for it.
struct RailMonth: Equatable, Hashable, Sendable {
    let bucket: String
    let count: Int

    init(bucket: String, count: Int) {
        self.bucket = bucket
        self.count = count
    }

    init(year: Int, month: Int, count: Int) {
        self.bucket = String(format: "%04d-%02d-01", year, month)
        self.count = count
    }
}

/// How the grid lays its months out.
struct RailShape: Equatable, Sendable {
    /// How many photos a row holds.
    var columns: Int
    /// A row's height, including spacing below it.
    var rowHeight: Double
    /// A month's header height above its rows; ignored when `flows` is `true`.
    var headerHeight: Double
    /// How much of the grid's height is visible at once.
    var viewport: Double
    /// When `true`, months flow continuously into shared rows without headers (iOS style).
    /// When `false`, each month begins a new row beneath its header (macOS style).
    var flows: Bool

    init(
        columns: Int,
        rowHeight: Double,
        headerHeight: Double,
        viewport: Double,
        flows: Bool = false
    ) {
        self.columns = columns
        self.rowHeight = rowHeight
        self.headerHeight = headerHeight
        self.viewport = viewport
        self.flows = flows
    }
}

/// A concrete position in the grid: a month index and how far into it.
struct RailPlace: Equatable, Sendable {
    /// Index of the month in the grid's order.
    var month: Int
    /// Photo row within the month (`nil` when pointing into the month header).
    /// When months flow on, a month's rows are those starting with one of its photos.
    var row: Int?
    /// Offset in points into that row or header.
    var offset: Double
}

/// A year label along the scroller, or `Now` at the newest end.
struct YearMark: Equatable, Sendable {
    var year: Int
    /// First month of the year (or newest month for `Now`), as an index in the grid's order.
    var month: Int
    /// Position along the scroller in `[0, 1]`.
    var fraction: Double
    /// `true` for the `Now` mark at the newest end.
    var now: Bool
}

/// Layout-true date scroller arithmetic ported from Verso's `rail.rs`.
///
/// Maps between scroll offsets `y` in the grid, normalized scroller fractions in `[0, 1]`,
/// month indices, exact `RailPlace` positions, and collision-free `YearMark` labels.
struct DateRail: Equatable, Sendable {
    private struct YearMonth: Equatable, Sendable {
        let year: Int
        let month: Int

        private static let gregorian = Calendar(identifier: .gregorian)

        /// Parses `"2025-04-01"`, `"2025-04-01T00:00:00.000Z"`, or `"2025-04"`.
        static func parse(_ text: String) -> YearMonth? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = trimmed.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count >= 2,
                  let year = Int(parts[0]),
                  parts[1].count == 2,
                  let month = Int(parts[1]),
                  (1...12).contains(month) else {
                return nil
            }
            if parts.count == 3 {
                let rest = parts[2]
                guard rest.count >= 2,
                      let day = Int(rest.prefix(2)),
                      DateComponents(year: year, month: month, day: day).isValidDate(in: gregorian) else {
                    return nil
                }
            } else {
                guard DateComponents(year: year, month: month, day: 1).isValidDate(in: gregorian) else {
                    return nil
                }
            }
            return YearMonth(year: year, month: month)
        }
    }

    private struct Room: Equatable, Sendable {
        let year: Int
        let top: Double
        let header: Double
        let rows: Int
    }

    private let months: [Room]
    private let newestFirst: Bool
    private let rowHeight: Double
    private let viewport: Double
    let height: Double

    /// Whether `bucket` parses as a calendar month bucket (vs search results or special sections).
    static func isMonth(_ bucket: String) -> Bool {
        YearMonth.parse(bucket) != nil
    }

    /// Whether every bucket string represents a calendar month.
    static func monthsAreDated(_ buckets: [String]) -> Bool {
        buckets.allSatisfy(isMonth)
    }

    /// Creates a scroller for `months` in grid order, or `nil` if any bucket is not a valid month.
    init?(months input: [RailMonth], shape: RailShape) {
        var parsed: [(YearMonth, Int)] = []
        parsed.reserveCapacity(input.count)
        for item in input {
            guard let ym = YearMonth.parse(item.bucket) else { return nil }
            parsed.append((ym, max(0, item.count)))
        }

        let columns = max(1, shape.columns)
        let rowHeight = Self.finite(shape.rowHeight)
        let headerHeight = shape.flows ? 0.0 : Self.finite(shape.headerHeight)

        var rooms: [Room] = []
        rooms.reserveCapacity(parsed.count)
        var top = 0.0
        var photosBefore = 0

        for (ym, count) in parsed {
            let rows: Int
            if shape.flows {
                // Rows whose first photo belongs to this month.
                rows = Self.divCeil(photosBefore + count, columns) - Self.divCeil(photosBefore, columns)
            } else {
                rows = Self.divCeil(count, columns)
            }
            let header = count == 0 ? 0.0 : headerHeight
            rooms.append(Room(year: ym.year, top: top, header: header, rows: rows))
            top += header + Double(rows) * rowHeight
            photosBefore += count
        }

        let newestFirst: Bool
        if let first = parsed.first?.0, let last = parsed.last?.0 {
            newestFirst = (first.year, first.month) >= (last.year, last.month)
        } else {
            newestFirst = true
        }

        self.months = rooms
        self.newestFirst = newestFirst
        self.rowHeight = rowHeight
        self.viewport = Self.finite(shape.viewport)
        self.height = top
    }

    /// How far the grid scrolls: total height minus viewport, or total height when it fits in view.
    private var span: Double {
        height > viewport ? height - viewport : height
    }

    /// Normalized scroller fraction in `[0, 1]` for scroll offset `y`.
    func fractionAt(y: Double) -> Double {
        let s = span
        guard s > 0.0, y.isFinite else { return 0.0 }
        return min(max(y / s, 0.0), 1.0)
    }

    /// Scroll offset `y` down the grid for scroller `fraction` in `[0, 1]`.
    func yAt(fraction: Double) -> Double {
        guard fraction.isFinite else { return 0.0 }
        return min(max(fraction, 0.0), 1.0) * span
    }

    /// Each month's top edge as a normalized scroller fraction.
    func tops() -> [Double] {
        months.map { fractionAt(y: $0.top) }
    }

    /// Number of photo rows owned by month at `month` index.
    func rows(in month: Int) -> Int {
        guard months.indices.contains(month) else { return 0 }
        return months[month].rows
    }

    /// Year labels along a scroller of `length` points with minimum `spacing` between marks,
    /// placing `Now` at the newest end and always keeping the newest year's own start label.
    func yearMarks(length: Double, spacing: Double) -> [YearMark] {
        guard !months.isEmpty else { return [] }
        let newest = newestFirst ? months[0] : months[months.count - 1]
        let (nowMonth, nowFraction) = newestFirst ? (0, 0.0) : (months.count - 1, 1.0)

        var starts: [(year: Int, index: Int)] = []
        for (index, month) in months.enumerated() {
            if let last = starts.last, last.year == month.year {
                if newestFirst {
                    starts[starts.count - 1].index = index
                }
            } else {
                starts.append((month.year, index))
            }
        }
        if !newestFirst {
            starts.reverse()
        }

        var marks = [YearMark(year: newest.year, month: nowMonth, fraction: nowFraction, now: true)]
        var reach = 0.0
        for (year, index) in starts {
            var fraction = fractionAt(y: months[index].top)
            var distance = abs(fraction - nowFraction) * length
            if marks.count == 1 {
                if distance < spacing {
                    let room = length > 0.0 ? min(spacing / length, 1.0) : 0.0
                    fraction = newestFirst ? room : 1.0 - room
                    distance = spacing
                }
            } else if distance - reach < spacing {
                continue
            }
            reach = distance
            marks.append(YearMark(year: year, month: index, fraction: fraction, now: false))
        }

        if !newestFirst {
            marks.reverse()
        }
        return marks
    }

    /// Index of the month at scroller `fraction` (skips zero-room months).
    func monthAt(fraction: Double) -> Int? {
        monthAtY(yAt(fraction: fraction))
    }

    /// Exact place in the grid corresponding to scroller `fraction`.
    func placeAt(fraction: Double) -> RailPlace? {
        let y = yAt(fraction: fraction)
        guard let index = monthAtY(y) else { return nil }
        let month = months[index]
        let within = max(0.0, y - month.top)
        if within < month.header || month.rows == 0 {
            return RailPlace(month: index, row: nil, offset: min(within, month.header))
        }
        let intoRows = within - month.header
        let row = rowHeight > 0.0
            ? min(Int(floor(intoRows / rowHeight)), month.rows - 1)
            : 0
        let offset = min(max(intoRows - Double(row) * rowHeight, 0.0), rowHeight)
        return RailPlace(month: index, row: row, offset: offset)
    }

    /// Offset in points down the grid for `place`. Out-of-range months resolve to `height`.
    func yOf(place: RailPlace) -> Double {
        guard months.indices.contains(place.month) else { return height }
        let month = months[place.month]
        let within: Double
        if let row = place.row {
            let clampedRow = min(max(0, row), max(0, month.rows - 1))
            within = month.header
                + Double(clampedRow) * rowHeight
                + min(Self.finite(place.offset), rowHeight)
        } else {
            within = min(Self.finite(place.offset), month.header)
        }
        return month.top + within
    }

    /// Scroller fraction in `[0, 1]` corresponding to `place`.
    func fractionOf(place: RailPlace) -> Double {
        fractionAt(y: yOf(place: place))
    }

    private func room(at index: Int) -> Double {
        let month = months[index]
        return month.header + Double(month.rows) * rowHeight
    }

    private func monthAtY(_ y: Double) -> Int? {
        guard !months.isEmpty else { return nil }
        var low = 0
        var high = months.count
        while low < high {
            let mid = low + (high - low) / 2
            if months[mid].top <= y {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let after = low
        if let found = (0..<after).reversed().first(where: { room(at: $0) > 0.0 }) {
            return found
        }
        if let found = (0..<months.count).first(where: { room(at: $0) > 0.0 }) {
            return found
        }
        return 0
    }

    private static func divCeil(_ numerator: Int, _ denominator: Int) -> Int {
        guard numerator > 0 else { return 0 }
        return (numerator - 1) / denominator + 1
    }

    private static func finite(_ length: Double) -> Double {
        length.isFinite ? max(0.0, length) : 0.0
    }
}
