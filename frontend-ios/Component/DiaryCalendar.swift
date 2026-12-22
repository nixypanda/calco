import ComposableArchitecture
import Foundation
import SwiftUI

@Reducer
public struct DiaryCalendar {
    public typealias Failure = DiaryServiceError

    public enum Phase: Equatable, Sendable {
        case loading
        case ready
        case loadingEarlier
        case failed(String, pose: RingoFailurePose? = nil)
    }

    @ObservableState
    public struct State: Equatable {
        public var today: LocalDiaryDate
        public let selection: LocalDiaryDate
        public let sessionGeneration: UInt64
        public var newestMonth: DiaryMonth
        public var oldestMonth: DiaryMonth
        public var summaries: [LocalDiaryDate: DiaryDaySummary]
        public var phase: Phase
        public var earlierError: String?
        public var requestID: UUID?
        public var didSelect: Bool
        var pendingOldestMonth: DiaryMonth?

        public init(
            today: LocalDiaryDate,
            selection: LocalDiaryDate,
            sessionGeneration: UInt64,
        ) {
            self.today = today
            self.selection = selection
            self.sessionGeneration = sessionGeneration

            let newestMonth = DiaryMonth(containing: today)
            let defaultOldest = newestMonth.shifted(by: -5)
            let selectionMonth = DiaryMonth(containing: selection)
            let oldestMonth: DiaryMonth = if selectionMonth < defaultOldest,
                                             selectionMonth >= newestMonth.shifted(by: -11)
            {
                selectionMonth
            } else {
                defaultOldest
            }

            self.newestMonth = newestMonth
            self.oldestMonth = oldestMonth
            summaries = [:]
            phase = .loading
            earlierError = nil
            requestID = nil
            didSelect = false
            pendingOldestMonth = nil
        }
    }

    public enum Action: Equatable, Sendable {
        case onAppear
        case summariesLoaded(UUID, Result<[DiaryDaySummary], Failure>)
        case loadEarlierTapped
        case retryTapped
        case todayChanged(LocalDiaryDate)
        case daySelected(LocalDiaryDate)
        case cancelTapped
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case selected(LocalDiaryDate)
        case cancelled
        case sessionExpired(generation: UInt64)
    }

    private enum CancelID: Hashable {
        case summaries
    }

    public struct Client: Sendable {
        public var summaries: @Sendable (
            _ from: LocalDiaryDate,
            _ toDate: LocalDiaryDate,
            _ expectedGeneration: UInt64,
        ) async throws -> [DiaryDaySummary]

        public func guarded(
            isCurrentGeneration: @escaping @MainActor @Sendable (UInt64) -> Bool,
        ) -> Self {
            let base = summaries
            return Self { from, toDate, expectedGeneration in
                let currentBefore = await MainActor.run { isCurrentGeneration(expectedGeneration) }
                guard currentBefore else { throw DiaryServiceError.cancelled }
                do {
                    let summaries = try await base(from, toDate, expectedGeneration)
                    let currentAfter = await MainActor.run { isCurrentGeneration(expectedGeneration) }
                    guard currentAfter else { throw DiaryServiceError.cancelled }
                    return summaries
                } catch {
                    if error is CancellationError {
                        throw error
                    }
                    let currentAfter = await MainActor.run { isCurrentGeneration(expectedGeneration) }
                    guard currentAfter else { throw DiaryServiceError.cancelled }
                    throw error
                }
            }
        }

        public static func guarded(
            base: @escaping @Sendable (
                LocalDiaryDate,
                LocalDiaryDate,
                UInt64,
            ) async throws -> [DiaryDaySummary],
            isCurrentGeneration: @escaping @MainActor @Sendable (UInt64) -> Bool,
        ) -> Self {
            Self(summaries: base).guarded(isCurrentGeneration: isCurrentGeneration)
        }
    }

    @Dependency(\.diaryCalendarClient) private var diaryCalendarClient
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .onAppear:
                guard state.phase == .loading, state.requestID == nil else { return .none }
                return startRequest(
                    state: &state,
                    from: state.oldestMonth.firstDay,
                    to: min(state.newestMonth.lastDay, state.today),
                )

            case let .summariesLoaded(id, result):
                guard id == state.requestID else { return .none }
                return applySummariesResult(state: &state, result: result)

            case .loadEarlierTapped:
                guard state.phase == .ready else { return .none }
                let nextOldest = state.oldestMonth.shifted(by: -6)
                let from = nextOldest.firstDay
                let toDate = state.oldestMonth.firstDay.addingDays(-1)
                state.pendingOldestMonth = nextOldest
                state.earlierError = nil
                let effect = startRequest(state: &state, from: from, to: toDate)
                state.phase = .loadingEarlier
                return effect

            case .retryTapped:
                guard case .failed = state.phase else { return .none }
                return startRequest(
                    state: &state,
                    from: state.oldestMonth.firstDay,
                    to: min(state.newestMonth.lastDay, state.today),
                )

            case let .todayChanged(newToday):
                guard newToday != state.today else { return .none }
                state.today = newToday
                let newNewestMonth = DiaryMonth(containing: newToday)
                guard newNewestMonth != state.newestMonth else { return .none }
                state.newestMonth = newNewestMonth
                let monthSpan = Self.monthIndex(newNewestMonth) - Self.monthIndex(state.oldestMonth)
                if monthSpan < 0 || monthSpan > 11 {
                    state.oldestMonth = newNewestMonth.shifted(by: -5)
                }
                state.pendingOldestMonth = nil
                state.earlierError = nil
                return startRequest(
                    state: &state,
                    from: state.oldestMonth.firstDay,
                    to: min(state.newestMonth.lastDay, state.today),
                )

            case let .daySelected(date):
                guard !state.didSelect, date <= state.today else { return .none }
                state.didSelect = true
                return .merge(
                    .cancel(id: CancelID.summaries),
                    .send(.delegate(.selected(date))),
                )

            case .cancelTapped:
                return .merge(
                    .cancel(id: CancelID.summaries),
                    .send(.delegate(.cancelled)),
                )

            case .delegate:
                return .none
            }
        }
    }

    private static func monthIndex(_ month: DiaryMonth) -> Int {
        month.year * 12 + (month.month - 1)
    }

    private func startRequest(
        state: inout State,
        from: LocalDiaryDate,
        to toDate: LocalDiaryDate,
    ) -> Effect<Action> {
        let requestID = uuid()
        state.requestID = requestID
        state.phase = .loading
        let generation = state.sessionGeneration
        let client = diaryCalendarClient
        return .run { send in
            let result: Result<[DiaryDaySummary], DiaryServiceError>
            do {
                let summaries = try await client.summaries(from, toDate, generation)
                result = .success(summaries)
            } catch {
                let serviceError: DiaryServiceError = if let typed = error as? DiaryServiceError {
                    typed
                } else if isUnauthorizedDiaryError(error) {
                    .unauthorized
                } else if isCancelledDiaryError(error) || error is CancellationError {
                    .cancelled
                } else {
                    .server(diaryErrorMessage(error))
                }
                result = .failure(serviceError)
            }
            await send(.summariesLoaded(requestID, result))
        }
        .cancellable(id: CancelID.summaries, cancelInFlight: true)
    }

    private func applySummariesResult(
        state: inout State,
        result: Result<[DiaryDaySummary], DiaryServiceError>,
    ) -> Effect<Action> {
        switch result {
        case let .success(loaded):
            var merged = state.summaries
            for summary in loaded {
                merged[summary.date] = summary
            }
            state.summaries = merged
            state.phase = .ready
            state.earlierError = nil
            if let pendingOldestMonth = state.pendingOldestMonth {
                state.oldestMonth = pendingOldestMonth
            }
            state.pendingOldestMonth = nil
            return .none

        case let .failure(error):
            if error == .unauthorized {
                let generation = state.sessionGeneration
                return .merge(
                    .cancel(id: CancelID.summaries),
                    .send(.delegate(.sessionExpired(generation: generation))),
                )
            }
            if error == .cancelled {
                if state.phase == .loadingEarlier || state.pendingOldestMonth != nil {
                    state.phase = .ready
                    state.pendingOldestMonth = nil
                    state.requestID = nil
                } else if state.phase == .loading {
                    state.requestID = nil
                    state.phase = .failed(diaryErrorMessage(error), pose: .from(error))
                }
                return .none
            }

            let message = diaryErrorMessage(error)
            let isEarlierLoad = state.phase == .loadingEarlier || state.pendingOldestMonth != nil
            if isEarlierLoad {
                state.phase = .ready
                state.earlierError = message
                state.pendingOldestMonth = nil
            } else {
                state.phase = .failed(message, pose: .from(error))
            }
            return .none
        }
    }
}

struct DiaryCalendarRingArc: Equatable, Sendable {
    let start: Double
    let end: Double
}

struct DiaryCalendarMacroSegment: Equatable, Sendable {
    let value: Double
    let macro: WidgetMacro
}

struct DiaryCalendarDayCellStyle: Equatable, Sendable {
    enum Fill: Equatable, Sendable {
        case accentSoft
        case none
    }

    enum Outline: Equatable, Sendable {
        case accent
        case none
    }

    let fill: Fill
    let outline: Outline
    let showsCalories: Bool
}

extension DiaryCalendar {
    /// The mini-ring's segment order and weight: protein ×4, carbs ×4, fat ×9.
    static func macroSegments(
        protein: Decimal,
        carbs: Decimal,
        fat: Decimal,
    ) -> [DiaryCalendarMacroSegment] {
        [
            DiaryCalendarMacroSegment(
                value: NSDecimalNumber(decimal: protein).doubleValue * 4,
                macro: .protein,
            ),
            DiaryCalendarMacroSegment(
                value: NSDecimalNumber(decimal: carbs).doubleValue * 4,
                macro: .carbs,
            ),
            DiaryCalendarMacroSegment(
                value: NSDecimalNumber(decimal: fat).doubleValue * 9,
                macro: .fat,
            ),
        ]
    }

    /// Today keeps its accent outline even when selected or unlogged.
    static func dayCellStyle(
        isToday: Bool,
        isSelected: Bool,
        hasSummary: Bool,
    ) -> DiaryCalendarDayCellStyle {
        DiaryCalendarDayCellStyle(
            fill: isSelected ? .accentSoft : .none,
            outline: isToday ? .accent : .none,
            showsCalories: hasSummary,
        )
    }

    static func weekdaySymbols(_ symbols: [String], firstWeekday: Int) -> [String] {
        guard !symbols.isEmpty else { return symbols }
        let count = symbols.count
        let offset = ((firstWeekday - 1) % count + count) % count
        return Array(symbols[offset...] + symbols[..<offset])
    }

    static func leadingBlankCount(firstDayWeekday: Int, firstWeekday: Int) -> Int {
        ((firstDayWeekday - firstWeekday) % 7 + 7) % 7
    }

    static func ringArcs(_ values: [Double], gapDegrees: Double) -> [DiaryCalendarRingArc] {
        let positive = values.filter { $0 > 0 && $0.isFinite }
        let total = positive.reduce(0, +)
        guard total > 0 else { return [] }
        let gap = positive.count > 1 ? gapDegrees : 0
        let available = max(0, 360 - Double(positive.count) * gap)
        var angle = -90.0
        var arcs: [DiaryCalendarRingArc] = []
        arcs.reserveCapacity(positive.count)
        for value in positive {
            let sweep = available * value / total
            arcs.append(DiaryCalendarRingArc(start: angle, end: angle + sweep))
            angle += sweep + gap
        }
        return arcs
    }
}

private struct MacroRing<Center: View>: View {
    let segments: [(value: Double, color: Color)]
    var lineWidth: CGFloat = 4
    var gapDegrees: Double = 6
    let center: () -> Center

    init(
        segments: [(value: Double, color: Color)],
        lineWidth: CGFloat = 4,
        gapDegrees: Double = 6,
        @ViewBuilder center: @escaping () -> Center,
    ) {
        self.segments = segments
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
        let positive = segments.filter { $0.value > 0 && $0.value.isFinite }
        let arcs = DiaryCalendar.ringArcs(positive.map(\.value), gapDegrees: gapDegrees)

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

        for (segment, arc) in zip(positive, arcs) {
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
                with: .color(segment.color),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt),
            )
        }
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

extension DiaryCalendar {
    struct Content: View {
        @Bindable private var store: StoreOf<DiaryCalendar>
        @SwiftUI.State private var scrollPositionID: String?
        @ScaledMetric(relativeTo: .footnote) private var cellSize: CGFloat = 36
        private let cellMinHeight: CGFloat = 56

        init(store: StoreOf<DiaryCalendar>) {
            self.store = store
            let selectionMonth = DiaryMonth(containing: store.state.selection)
            let initialID: String? = if selectionMonth != store.state.newestMonth,
                                        selectionMonth >= store.state.oldestMonth,
                                        selectionMonth <= store.state.newestMonth
            {
                selectionMonth.id
            } else {
                nil
            }
            _scrollPositionID = SwiftUI.State(initialValue: initialID)
        }

        /// Seven columns have to share the sheet at every text size. A minimum
        /// width that grows with the text overflows the sheet, and the scroll
        /// view then never settles its layout.
        private var columns: [GridItem] {
            Array(repeating: GridItem(.flexible(minimum: 0), spacing: Spacing.xxs), count: 7)
        }

        var body: some View {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        if case .loading = store.phase {
                            loadingRow
                        }
                        if case let .failed(message, pose) = store.phase {
                            loadFailure(message, pose: pose)
                        }
                        ForEach(months, id: \.id) { month in
                            monthSection(month)
                        }
                        loadEarlierButton
                        if let earlierError = store.earlierError {
                            Notice(
                                message: earlierError,
                                tone: .error,
                                messageIdentifier: "diary.calendar.earlierError",
                            )
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, Spacing.m)
                    .padding(.vertical, Spacing.s)
                }
                .scrollPosition(id: $scrollPositionID, anchor: .top)
                .adaptiveContentWidth(560)
                .navigationTitle(String(localized: "diary.calendar"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "diary.common.cancel")) {
                            store.send(.cancelTapped)
                        }
                        .accessibilityIdentifier("diary.calendar.cancel")
                    }
                }
            }
            .task {
                store.send(.onAppear)
            }
            // Full-height sheet keeps the month grid readable on small phones
            // and in landscape on iPad mini.
            .presentationDetents([.large])
            .accessibilityIdentifier("diary.calendar.sheet")
        }

        private var months: [DiaryMonth] {
            var result: [DiaryMonth] = []
            var month = store.newestMonth
            while month >= store.oldestMonth {
                result.append(month)
                month = month.shifted(by: -1)
            }
            return result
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

        private func loadFailure(_ message: String, pose: RingoFailurePose?) -> some View {
            ContentState.loadFailure(
                message: message,
                pose: pose,
                retry: UiAction(
                    String(localized: "diary.common.retry"),
                    identifier: "diary.calendar.retry",
                ) {
                    store.send(.retryTapped)
                },
            )
        }

        private var loadEarlierButton: some View {
            Button {
                store.send(.loadEarlierTapped)
            } label: {
                Group {
                    if store.phase == .loadingEarlier {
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
            .disabled(store.phase != .ready)
            .accessibilityIdentifier("diary.calendar.loadEarlier")
            .accessibilityLabel(
                store.phase == .loadingEarlier
                    ? String(localized: "diary.calendar.loading")
                    : String(localized: "diary.calendar.loadEarlier"),
            )
        }

        private func monthSection(_ month: DiaryMonth) -> some View {
            VStack(alignment: .leading, spacing: Spacing.s) {
                Text(monthTitle(month))
                    .font(.headline)
                    .padding(.horizontal, Spacing.xs)
                LazyVGrid(columns: columns, spacing: 0) {
                    ForEach(Array(orderedWeekdaySymbols.enumerated()), id: \.offset) { _, symbol in
                        Text(symbol)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 24)
                    }
                    ForEach(0 ..< leadingBlankCount(for: month), id: \.self) { _ in
                        Color.clear
                            .frame(minHeight: cellMinHeight)
                    }
                    ForEach(1 ... month.dayCount, id: \.self) { day in
                        dayCell(LocalDiaryDate(year: month.year, month: month.month, day: day))
                    }
                }
                // Larger digits cannot fit a seventh of the sheet; the large
                // content viewer shows the full date instead.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .padding(.vertical, Spacing.s)
            .id(month.id)
        }

        private var orderedWeekdaySymbols: [String] {
            DiaryCalendar.weekdaySymbols(
                Calendar.current.veryShortStandaloneWeekdaySymbols,
                firstWeekday: Calendar.current.firstWeekday,
            )
        }

        private func monthTitle(_ month: DiaryMonth) -> String {
            guard let date = DiaryDateConversion.date(from: month.firstDay) else {
                return month.id
            }
            return date.formatted(Date.FormatStyle().month(.wide).year())
        }

        private func leadingBlankCount(for month: DiaryMonth) -> Int {
            guard let date = DiaryDateConversion.date(from: month.firstDay) else { return 0 }
            var calendar = DiaryDateConversion.diaryCalendar
            calendar.firstWeekday = Calendar.current.firstWeekday
            let weekday = calendar.component(.weekday, from: date)
            return DiaryCalendar.leadingBlankCount(
                firstDayWeekday: weekday,
                firstWeekday: calendar.firstWeekday,
            )
        }

        @ViewBuilder
        private func dayCell(_ date: LocalDiaryDate) -> some View {
            let isFuture = date > store.today
            let isToday = date == store.today
            let isSelected = date == store.selection
            let summary = store.summaries[date]
            let style = DiaryCalendar.dayCellStyle(
                isToday: isToday,
                isSelected: isSelected,
                hasSummary: summary != nil,
            )

            if isFuture {
                VStack(spacing: Spacing.xxs) {
                    Text("\(date.day)")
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
                .accessibilityLabel(futureLabel(date))
                .accessibilityAddTraits(.isStaticText)
            } else {
                Button {
                    store.send(.daySelected(date))
                } label: {
                    dayContent(date: date, summary: summary, style: style)
                        .frame(maxWidth: .infinity, minHeight: cellMinHeight)
                        .background {
                            if style.fill == .accentSoft {
                                RoundedRectangle(cornerRadius: CornerRadius.control, style: .continuous)
                                    .fill(FamilyPalette.accentSoft)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityShowsLargeContentViewer {
                    Text(dayAccessibilityLabel(date: date, summary: summary))
                }
                .accessibilityLabel(dayAccessibilityLabel(date: date, summary: summary))
                .accessibilityIdentifier("diary.calendar.day.\(date.formatted)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }

        private func dayContent(
            date: LocalDiaryDate,
            summary: DiaryDaySummary?,
            style: DiaryCalendarDayCellStyle,
        ) -> some View {
            VStack(spacing: Spacing.xxs) {
                ZStack {
                    if let summary {
                        MacroRing(
                            segments: macroSegments(for: summary),
                            lineWidth: 3.5,
                            gapDegrees: 8,
                        ) {
                            Text("\(date.day)")
                                .numeral(.footnote, weight: .semibold)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .dayCircle(diameter: cellSize)
                    } else {
                        Text("\(date.day)")
                            .numeral(.footnote, weight: .semibold)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .dayCircle(diameter: cellSize)
                    }
                    if style.outline == .accent {
                        Circle()
                            .stroke(Color.accentColor, lineWidth: 1.5)
                            .dayCircle(diameter: cellSize)
                    }
                }
                .dayCircle(diameter: cellSize)

                if style.showsCalories, let summary {
                    Text(DiaryCalendarFormat.compactCalories(summary.energyKcal))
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

        private func macroSegments(for summary: DiaryDaySummary) -> [(value: Double, color: Color)] {
            DiaryCalendar.macroSegments(
                protein: summary.proteinG,
                carbs: summary.carbsG,
                fat: summary.fatG,
            )
            .map { (value: $0.value, color: MacroPalette.color($0.macro)) }
        }

        private func dayAccessibilityLabel(
            date: LocalDiaryDate,
            summary: DiaryDaySummary?,
        ) -> String {
            let dateText = fullDateText(date)
            if let summary {
                return String(
                    format: String(localized: "diary.calendar.day.logged"),
                    dateText,
                    roundedKcalText(summary.energyKcal),
                )
            }
            return String(
                format: String(localized: "diary.calendar.day.empty"),
                dateText,
            )
        }

        private func futureLabel(_ date: LocalDiaryDate) -> String {
            String(
                format: String(localized: "diary.calendar.day.future"),
                fullDateText(date),
            )
        }

        private func fullDateText(_ date: LocalDiaryDate) -> String {
            guard let foundationDate = DiaryDateConversion.date(from: date) else {
                return date.formatted
            }
            return foundationDate.formatted(
                .dateTime.weekday(.wide).day().month(.wide).year(),
            )
        }

        private func roundedKcalText(_ kcal: Decimal) -> String {
            var source = kcal
            var rounded = Decimal()
            NSDecimalRound(&rounded, &source, 0, .plain)
            let value = NSDecimalNumber(decimal: rounded).int64Value
            return value.formatted(.number)
        }
    }
}

public extension DependencyValues {
    var diaryCalendarClient: DiaryCalendar.Client {
        get { self[DiaryCalendarClientKey.self] }
        set { self[DiaryCalendarClientKey.self] = newValue }
    }
}

private enum DiaryCalendarClientKey: DependencyKey {
    static let liveValue: DiaryCalendar.Client = .init { _, _, _ in
        throw DiaryServiceError.unknown
    }

    static let testValue: DiaryCalendar.Client = .init { _, _, _ in
        throw DiaryServiceError.unknown
    }
}
