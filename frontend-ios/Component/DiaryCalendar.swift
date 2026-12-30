import CalCoCore
import SwiftUI

struct DiaryCalendar: View {
    let view: CalendarView
    /// The day the diary shows, as `YYYY-MM-DD`.
    let selected: String
    let page: PageContext
    let send: @MainActor (CalendarEvent) -> Void
    @State private var scrolledMonth: String?
    @ScaledMetric(relativeTo: .footnote) private var cellSize: CGFloat = 36
    private let cellMinHeight: CGFloat = 56

    /// Seven columns have to share the sheet at every text size. A minimum
    /// width that grows with the text overflows the sheet, and the scroll
    /// view then never settles its layout.
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 0), spacing: Spacing.xxs), count: 7)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                switch view.status {
                case .loading:
                    loadingRow
                case let .failed(problem):
                    LoadFailure(problem: problem, retryIdentifier: "diary.calendar.retry")
                case .ready:
                    ForEach(view.months, id: \.key, content: monthSection)
                    loadEarlierButton
                    if let error = view.earlierError {
                        Notice(message: error, tone: .error, messageIdentifier: "diary.calendar.earlierError")
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.s)
        }
        .scrollPosition(id: $scrolledMonth, anchor: .top)
        .onChange(of: view.status == .ready, initial: true) { _, isReady in
            let month = String(selected.prefix(7))
            if isReady, scrolledMonth == nil, month != view.months.first?.key {
                scrolledMonth = month
            }
        }
        .navigationTitle(String(localized: "diary.calendar"))
        .navigationBarTitleDisplayMode(.inline)
        .leavable(page, identifier: "diary.calendar.cancel")
        // Full-height sheet keeps the month grid readable on small phones
        // and in landscape on iPad mini.
        .presentationDetents([.large])
        .accessibilityIdentifier("diary.calendar.sheet")
    }

    private var loadingRow: some View {
        HStack(spacing: Spacing.s) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(String(localized: "diary.calendar.loading"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("diary.calendar.loading")
        }
        .padding(.horizontal, Spacing.xs)
    }

    private var loadEarlierButton: some View {
        Button {
            send(.loadEarlier)
        } label: {
            Group {
                if view.loadingEarlier {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                } else {
                    Text(String(localized: "diary.calendar.loadEarlier"))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(view.loadingEarlier)
        .accessibilityIdentifier("diary.calendar.loadEarlier")
        .accessibilityLabel(view.loadingEarlier
            ? String(localized: "diary.calendar.loading")
            : String(localized: "diary.calendar.loadEarlier"))
    }

    private func monthSection(_ month: MonthView) -> some View {
        let days = month.cells.compactMap(\.self)
        return VStack(alignment: .leading, spacing: Spacing.s) {
            Text(month.title)
                .font(.headline)
                .padding(.horizontal, Spacing.xs)
            LazyVGrid(columns: columns, spacing: 0) {
                ForEach(Array(weekdays.enumerated()), id: \.offset) { _, symbol in
                    Text(symbol)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 24)
                }
                ForEach(0 ..< blanks(before: days.first?.date), id: \.self) { _ in
                    Color.clear
                        .frame(minHeight: cellMinHeight)
                }
                ForEach(days, id: \.date, content: dayCell)
            }
            // Larger digits cannot fit a seventh of the sheet; the large
            // content viewer shows the full date instead.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .padding(.vertical, Spacing.s)
        .id(month.key)
    }

    /// The core's weeks start on Monday; here they follow the region.
    private var weekdays: [String] {
        let symbols = Calendar.current.veryShortStandaloneWeekdaySymbols
        let first = Calendar.current.firstWeekday - 1
        return Array(symbols[first...] + symbols[..<first])
    }

    private func blanks(before day: String?) -> Int {
        guard let date = day.flatMap(DiaryDayText.date) else { return 0 }
        let weekday = Calendar.gregorianInCurrentTimeZone.component(.weekday, from: date)
        return (weekday - Calendar.current.firstWeekday + 7) % 7
    }

    @ViewBuilder
    private func dayCell(_ cell: CellView) -> some View {
        let isSelected = cell.date == selected

        if cell.isFuture {
            VStack(spacing: Spacing.xxs) {
                Text("\(cell.day)")
                    .numeral(.footnote, weight: .semibold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(.tertiary)
                    .dayCircle(diameter: cellSize)
                Text(verbatim: " ")
                    .font(.caption2)
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: cellMinHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(
                format: String(localized: "diary.calendar.day.future"),
                DiaryDayText.spoken(cell.date, isToday: false),
            ))
            .accessibilityAddTraits(.isStaticText)
        } else {
            Button {
                send(.openDay(cell.date))
            } label: {
                dayContent(cell)
                    .frame(maxWidth: .infinity, minHeight: cellMinHeight)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: CornerRadius.control, style: .continuous)
                                .fill(FamilyPalette.accentSoft)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityShowsLargeContentViewer {
                Text(cell.accessibility)
            }
            .accessibilityLabel(cell.accessibility)
            .accessibilityIdentifier("diary.calendar.day.\(cell.date)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    private func dayContent(_ cell: CellView) -> some View {
        VStack(spacing: Spacing.xxs) {
            ZStack {
                if cell.kcal != nil {
                    MacroRing(
                        shares: cell.macroShares,
                        lineWidth: 3.5,
                        gapDegrees: 8,
                    ) {
                        Text("\(cell.day)")
                            .numeral(.footnote, weight: .semibold)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .dayCircle(diameter: cellSize)
                } else {
                    Text("\(cell.day)")
                        .numeral(.footnote, weight: .semibold)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .dayCircle(diameter: cellSize)
                }
                if cell.isToday {
                    Circle()
                        .stroke(Color.accentColor, lineWidth: 1.5)
                        .dayCircle(diameter: cellSize)
                }
            }
            .dayCircle(diameter: cellSize)

            if let kcal = cell.kcal {
                Text(kcal)
                    .numeral(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } else {
                Text(verbatim: " ")
                    .numeral(.caption2)
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct MacroRing<Center: View>: View {
    /// Protein, carbs and fat.
    let shares: [Double]
    var lineWidth: CGFloat = 4
    var gapDegrees: Double = 6
    let center: () -> Center

    init(
        shares: [Double],
        lineWidth: CGFloat = 4,
        gapDegrees: Double = 6,
        @ViewBuilder center: @escaping () -> Center,
    ) {
        self.shares = shares
        self.lineWidth = lineWidth
        self.gapDegrees = gapDegrees
        self.center = center
    }

    var body: some View {
        ZStack {
            Canvas { context, size in
                draw(in: &context, size: size)
            }
            .accessibilityHidden(true)
            center()
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let radius = min(size.width, size.height) / 2 - lineWidth / 2
        guard radius > 0 else { return }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let positive = zip(WidgetMacro.allCases, shares).filter { $0.1 > 0 }
        let arcs = Self.arcs(positive.map(\.1), gapDegrees: gapDegrees)

        guard !arcs.isEmpty else {
            var track = Path()
            track.addArc(
                center: center,
                radius: radius,
                startAngle: .degrees(-90),
                endAngle: .degrees(270),
                clockwise: false,
            )
            context.stroke(
                track,
                with: .color(FamilyPalette.track),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt),
            )
            return
        }

        for ((macro, _), arc) in zip(positive, arcs) {
            var path = Path()
            path.addArc(
                center: center,
                radius: radius,
                startAngle: .degrees(arc.start),
                endAngle: .degrees(arc.end),
                clockwise: false,
            )
            context.stroke(
                path,
                with: .color(MacroPalette.color(macro)),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt),
            )
        }
    }

    static func arcs(_ values: [Double], gapDegrees: Double) -> [(start: Double, end: Double)] {
        let positive = values.filter { $0 > 0 && $0.isFinite }
        let total = positive.reduce(0, +)
        guard total > 0 else { return [] }
        let gap = positive.count > 1 ? gapDegrees : 0
        let available = max(0, 360 - Double(positive.count) * gap)
        var angle = -90.0
        var arcs: [(start: Double, end: Double)] = []
        arcs.reserveCapacity(positive.count)
        for value in positive {
            let sweep = available * value / total
            arcs.append((start: angle, end: angle + sweep))
            angle += sweep + gap
        }
        return arcs
    }
}

private extension View {
    /// A circle's frame that shrinks to its column when the scaled diameter
    /// is wider than a seventh of the sheet.
    func dayCircle(diameter: CGFloat) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity)
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: diameter, maxHeight: diameter)
    }
}
