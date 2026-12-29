import CalCoCore
import SwiftUI

struct DiaryDay: View {
    /// The shown day, or a neighbour sliding in beside it.
    struct DayPage: Equatable {
        enum Mode { case live, preview }

        let mode: Mode
        let day: DayView

        static func live(_ day: DayView) -> Self {
            Self(mode: .live, day: day)
        }

        static func preview(_ day: DayView) -> Self {
            Self(mode: .preview, day: day)
        }

        var isToday: Bool {
            day.isToday
        }

        var isPlaceholder: Bool {
            day.status == .loading
        }

        var summary: SummaryView {
            day.summary ?? .placeholder
        }

        var failure: Problem? {
            if case let .failed(problem) = day.status {
                problem
            } else {
                nil
            }
        }
    }

    enum PreviewDirection {
        case previous
        case next
    }

    /// Tuned to the day-swipe gesture, so not on the shared `Motion` scale.
    private enum PagerMotion {
        static let commit: TimeInterval = 0.24
        static let settleResponse: TimeInterval = 0.28
    }

    /// Transient day-paging state.
    private struct PagerState {
        var model = DiaryPagerModel()
        var offset: CGFloat = 0
        var previewPrevious: DayPage?
        var previewNext: DayPage?
        var originDate: String?
        var commitOrigin: String?
        var commitDirection: DiaryPagerModel.Direction?
        var scrollProxy: ScrollViewProxy?
        var width: CGFloat = 0
        var isActive = false
        var isCommitting = false
        var isVerticalScrollDisabled = false
        var generation = 0
        /// Reduce Motion: fade progress and which preview is fading in.
        var progress: CGFloat = 0
        var incomingDirection: PreviewDirection?
        var commitHapticTrigger = 0
        var todayClampTrigger = 0
    }

    let view: DiaryView
    /// Whether something covers the day, so a drag can't turn it.
    let isCovered: Bool
    /// The row open beside the day in the two-pane layout, if any.
    let selectedLogID: String?
    let onOpenSettings: (String) -> Void
    /// `nil` beside a pane that already shows nutrition.
    let onOpenNutrition: (() -> Void)?
    let send: @MainActor (DiaryEvent) -> Void

    @Environment(AppCore.self) private var core
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var pager = PagerState()
    @State private var pagerHandle = DiaryPagerGestureHandle()
    @State private var reviewedSlot: MealSlot?

    /// The core lists the day before, this one, and the day after unless that is in the future.
    private var current: DayView {
        view.days[1]
    }

    private var previous: DayView? {
        view.days.first
    }

    private var next: DayView? {
        view.days.count > 2 ? view.days[2] : nil
    }

    private var valueTransition: Animation? {
        reduceMotion ? nil : .easeInOut(duration: Motion.standard)
    }

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    /// Short copy for phone-width and accessibility layouts.
    private var usesCompactWidth: Bool {
        horizontalSizeClass == .compact || usesAccessibilityLayout
    }

    private var review: (slot: DiarySectionView, latest: LatestView)? {
        guard let reviewedSlot, let section = current.sections.first(where: { $0.slot == reviewedSlot }),
              let latest = section.latest else { return nil }
        return (section, latest)
    }

    var body: some View {
        dayList
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let onOpenNutrition {
                        Button(action: onOpenNutrition) {
                            Image(systemName: "chart.bar.doc.horizontal")
                        }
                        .accessibilityLabel(String(localized: "nutrition.title"))
                        .accessibilityIdentifier("diary.nutrition")
                        .disabled(current.status != .ready)
                    }
                    Menu {
                        Button {
                            onOpenSettings("/settings/goals")
                        } label: {
                            Label(String(localized: "diary.editGoals"), systemImage: "target")
                        }
                        .accessibilityIdentifier("diary.editGoals")
                        Button {
                            onOpenSettings("/settings/diary")
                        } label: {
                            Label(String(localized: "diary.manageSlots"), systemImage: "list.bullet")
                        }
                        .accessibilityIdentifier("diary.manageSlots")
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(String(localized: "diary.menu"))
                    .accessibilityIdentifier("diary.menu")
                }
            }
            .sheet(isPresented: Binding(get: { review != nil }, set: {
                if !$0 {
                    reviewedSlot = nil
                }
            })) {
                if let review {
                    DiaryLatestReview(
                        destination: [
                            DiaryDayText.title(current.date, isToday: current.isToday), review.slot.title,
                        ].joined(separator: ", "),
                        latest: review.latest,
                        error: view.error,
                        isBusy: review.slot.copying,
                        cancel: { reviewedSlot = nil },
                        submit: {
                            if let slot = review.slot.slot {
                                send(.copyLatest(slot))
                            }
                        },
                    )
                }
            }
            .sensoryFeedback(.success, trigger: view.celebrating) { _, isCelebrating in isCelebrating }
            .onChange(of: view.celebrating) { _, celebrating in
                guard celebrating else { return }
                AccessibilityNotification.Announcement(
                    String(localized: "diary.celebration.proteinGoalReached"),
                ).post()
            }
    }

    private func pageList(_ page: DayPage) -> some View {
        List {
            headerSection(page)
            if page.isPlaceholder {
                ForEach(view.slots, id: \.slot) { slot in
                    placeholderMealSection(slot)
                }
            } else {
                ForEach(page.day.sections, id: \.title) { section in
                    mealSection(page, section: section)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(FamilyPalette.paper)
        .contentMargins(.top, 0, for: .scrollContent)
    }

    /// Non-interactive neighbour page behind a drag. The container carries
    /// the only identifier; everything inside it is hidden from
    /// accessibility so no `diary.*` element of the preview leaks out.
    private func previewPageView(_ page: DayPage, direction: PreviewDirection) -> some View {
        ZStack {
            FamilyPalette.paper
            pageList(page)
                .scrollDisabled(true)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier(direction == .previous ? "diary.preview.prev" : "diary.preview.next")
    }

    // MARK: - Day paging

    private func canStartPaging() -> Bool {
        scenePhase == .active && !pager.isCommitting
    }

    private var layoutSign: CGFloat {
        layoutDirection == .rightToLeft ? -1 : 1
    }

    /// Logical pager offset rendered on screen (mirrored in RTL).
    private var pagerDisplayOffset: CGFloat {
        DiaryPagerModel.displayOffset(pager.offset, isRightToLeft: layoutDirection == .rightToLeft)
    }

    private var previousPageOffset: CGFloat {
        pagerDisplayOffset - layoutSign * pager.width
    }

    private var nextPageOffset: CGFloat {
        pagerDisplayOffset + layoutSign * pager.width
    }

    private func incomingDirection(for translationX: CGFloat) -> PreviewDirection? {
        if translationX > 0 {
            return pager.previewPrevious == nil ? nil : .previous
        }
        if translationX < 0 {
            return pager.previewNext == nil ? nil : .next
        }
        return nil
    }

    /// Reduce Motion keeps the outgoing page in place and dims it only
    /// while an incoming preview is actually fading in.
    private var reduceMotionDim: CGFloat {
        pager.incomingDirection == nil ? 1 : 1 - 0.4 * pager.progress
    }

    private func shouldReceivePagerTouch(_ touch: UITouch) -> Bool {
        guard canStartPaging(), !isCovered else { return false }
        if UIAccessibility.isVoiceOverRunning {
            return false
        }
        // Rows are full width and an open swipe action shifts the row
        // sideways, so only the touch's vertical position decides.
        return !DiaryLogRowMarkerView.isLogRowTouch(touch)
    }

    private func pagerInput(
        translation: CGPoint,
        velocity: CGPoint,
        width: CGFloat,
    ) -> DiaryPagerModel.Input {
        // Layout direction is applied here, once, on the way into the
        // model; every rendered offset goes through displayOffset.
        DiaryPagerModel.Input(
            deltaX: translation.x * layoutSign,
            deltaY: translation.y,
            velocityX: velocity.x * layoutSign,
            // UIKit has no predicted end translation.
            predictedDx: (translation.x + 0.1 * velocity.x) * layoutSign,
            width: width,
            isToday: next == nil,
        )
    }

    private func handlePagerEvent(
        _ event: DiaryPagerGestureEvent,
        width: CGFloat,
        proxy: ScrollViewProxy,
    ) {
        switch event {
        case let .began(translation, velocity):
            guard beginPager(width: width, proxy: proxy) else { return }
            trackPager(translation: translation, velocity: velocity, width: width)
        case let .changed(translation, velocity):
            trackPager(translation: translation, velocity: velocity, width: width)
        case let .ended(translation, velocity):
            endPager(translation: translation, velocity: velocity, width: width)
        case .cancelled, .failed:
            resetPager(cancelRecognizer: false)
        }
    }

    private func beginPager(width: CGFloat, proxy: ScrollViewProxy) -> Bool {
        guard !pager.isActive, canStartPaging(), width > 0 else { return false }
        pager.generation += 1
        pager.model.begin()
        pager.originDate = current.date
        pager.scrollProxy = proxy
        pager.width = width
        pager.offset = 0
        pager.progress = 0
        pager.incomingDirection = nil
        pager.previewPrevious = nil
        pager.previewNext = nil
        pager.isActive = true
        return true
    }

    private func trackPager(translation: CGPoint, velocity: CGPoint, width: CGFloat) {
        guard pager.isActive, !pager.isCommitting, let origin = pager.originDate else { return }
        let tracking = pager.model.track(pagerInput(
            translation: translation,
            velocity: velocity,
            width: width,
        ))
        if tracking.todayLimitClamped {
            pager.todayClampTrigger += 1
        }
        switch tracking.axisLock {
        case .undecided, .vertical:
            // A vertically locked gesture never moves the page.
            pager.offset = 0
            pager.progress = 0
            pager.incomingDirection = nil
        case .horizontal:
            if pager.previewPrevious == nil {
                guard current.date == origin else {
                    resetPager(cancelRecognizer: true)
                    return
                }
                // Snapshots are taken once at the horizontal lock.
                pager.previewPrevious = previous.map(DayPage.preview)
                pager.previewNext = next.map(DayPage.preview)
                // Freeze vertical scrolling only once the axis is horizontal.
                pager.isVerticalScrollDisabled = true
            }
            if reduceMotion {
                // No horizontal translation: the incoming page fades in.
                pager.offset = 0
                pager.progress = tracking.pagingProgress
                pager.incomingDirection = incomingDirection(for: translation.x * layoutSign)
            } else {
                pager.offset = tracking.offset
            }
        }
    }

    private func endPager(translation: CGPoint, velocity: CGPoint, width: CGFloat) {
        guard pager.isActive, !pager.isCommitting, let origin = pager.originDate else {
            resetPager(cancelRecognizer: false)
            return
        }
        let direction = pager.model.release(pagerInput(
            translation: translation,
            velocity: velocity,
            width: width,
        ))
        let hasPreview = direction == .previous ? pager.previewPrevious != nil : pager.previewNext != nil
        if let direction, hasPreview, current.date == origin {
            commitPager(direction: direction, origin: origin)
        } else {
            settlePager()
        }
    }

    private func commitPager(
        direction: DiaryPagerModel.Direction,
        origin: String,
    ) {
        pager.isCommitting = true
        pager.commitOrigin = origin
        pager.commitDirection = direction
        pager.isVerticalScrollDisabled = true
        pager.commitHapticTrigger += 1
        let destination = direction == .previous ? pager.width : -pager.width
        let generation = pager.generation
        if reduceMotion {
            // Fade the incoming page to fully opaque, then swap.
            withAnimation(.easeOut(duration: Motion.standard)) {
                pager.progress = 1
            } completion: {
                guard pager.generation == generation else { return }
                finishCommitPager()
            }
        } else {
            withAnimation(.easeOut(duration: PagerMotion.commit)) {
                pager.offset = destination
            } completion: {
                guard pager.generation == generation else { return }
                finishCommitPager()
            }
        }
    }

    /// The one non-animated swap: send the date change, reset the offset,
    /// drop the previews and put the incoming page at the top.
    private func finishCommitPager() {
        guard pager.isCommitting else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let direction = pager.commitDirection
            let stillOnOrigin = pager.commitOrigin == current.date
            pager.isActive = false
            pager.isCommitting = false
            pager.offset = 0
            pager.progress = 0
            pager.incomingDirection = nil
            pager.previewPrevious = nil
            pager.previewNext = nil
            pager.isVerticalScrollDisabled = false
            pager.originDate = nil
            pager.commitOrigin = nil
            pager.commitDirection = nil
            if stillOnOrigin, let direction {
                send(direction == .previous ? .previousDay : .nextDay)
                pager.scrollProxy?.scrollTo("diary.pageTop", anchor: .top)
            }
            pager.scrollProxy = nil
        }
    }

    private func settlePager() {
        pager.isActive = false
        pager.isVerticalScrollDisabled = false
        pager.originDate = nil
        pager.offset = 0
        let generation = pager.generation
        let clearPreviews = {
            guard pager.generation == generation, !pager.isActive else { return }
            pager.previewPrevious = nil
            pager.previewNext = nil
            pager.incomingDirection = nil
            pager.scrollProxy = nil
        }
        if reduceMotion {
            withAnimation(.easeOut(duration: Motion.standard)) {
                pager.progress = 0
            } completion: {
                clearPreviews()
            }
        } else {
            withAnimation(.spring(response: PagerMotion.settleResponse, dampingFraction: 0.9)) {
                pager.offset = 0
            } completion: {
                // Keep the preview under the spring-back; a new drag bumps the
                // generation and must not be clobbered by this completion.
                clearPreviews()
            }
        }
    }

    /// Every interruption ends here: no commit, no stuck offset, no stuck
    /// scroll freeze. `cancelRecognizer` also cancels the UIKit pan.
    private func resetPager(cancelRecognizer: Bool) {
        pager.generation += 1
        pager.isActive = false
        pager.isCommitting = false
        pager.offset = 0
        pager.progress = 0
        pager.incomingDirection = nil
        pager.previewPrevious = nil
        pager.previewNext = nil
        pager.isVerticalScrollDisabled = false
        pager.originDate = nil
        pager.commitOrigin = nil
        pager.commitDirection = nil
        pager.scrollProxy = nil
        pager.model.cancel()
        if cancelRecognizer {
            let handle = pagerHandle
            Task { @MainActor in
                handle.cancel()
            }
        }
    }

    private var dayList: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .topLeading) {
                pageList(.live(current))
                    .accessibilityIdentifier(current.status == .loading ? "diary.loading" : "diary.list")
                    .scrollDisabled(pager.isVerticalScrollDisabled)
                    .offset(x: reduceMotion ? 0 : pagerDisplayOffset)
                    .opacity(reduceMotion ? reduceMotionDim : 1)
                    .refreshable { core.send(.foreground) }
                    .task(id: view.highlighted) {
                        guard let id = view.highlighted else { return }
                        await Task.yield()
                        withAnimation(valueTransition) {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                if reduceMotion {
                    if let direction = pager.incomingDirection,
                       let incoming = direction == .previous ? pager.previewPrevious : pager.previewNext
                    {
                        // Stacked at offset 0 and faded in; nothing translates.
                        previewPageView(incoming, direction: direction)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(pager.progress)
                    }
                } else {
                    if let previous = pager.previewPrevious {
                        previewPageView(previous, direction: .previous)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .offset(x: previousPageOffset)
                    }
                    if let next = pager.previewNext {
                        previewPageView(next, direction: .next)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .offset(x: nextPageOffset)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.width
            } action: { width in
                pager.width = width
            }
            .gesture(DiaryPagerGesture(
                handle: pagerHandle,
                shouldReceiveTouch: shouldReceivePagerTouch,
                onEvent: { event in
                    handlePagerEvent(event, width: pager.width, proxy: proxy)
                },
                onSecondTouch: { resetPager(cancelRecognizer: true) },
            ))
            .onChange(of: current.date) { _, newDate in
                guard let origin = pager.originDate, newDate != origin,
                      pager.isActive || pager.isCommitting else { return }
                resetPager(cancelRecognizer: true)
            }
            .onChange(of: reduceMotion) { _, _ in
                resetPager(cancelRecognizer: true)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase != .active {
                    resetPager(cancelRecognizer: true)
                }
            }
            .onChange(of: isCovered) { _, covered in
                if covered {
                    resetPager(cancelRecognizer: true)
                }
            }
            .onDisappear {
                resetPager(cancelRecognizer: true)
            }
            .sensoryFeedback(.impact(weight: .light), trigger: pager.commitHapticTrigger)
            .sensoryFeedback(.impact(flexibility: .rigid), trigger: pager.todayClampTrigger)
        }
    }

    private func headerSection(_ page: DayPage) -> some View {
        Section {
            headerRow {
                if page.mode == .live {
                    dateNavigationRow(page).id("diary.pageTop")
                } else {
                    dateNavigationRow(page)
                }
            }
            if let problem = page.failure {
                headerRow {
                    LoadFailure(problem: problem, retryIdentifier: pageIdentifier(page, "diary.retry"))
                        .padding()
                        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.error"))
                }
            } else {
                headerRow { summaryCard(page) }
            }
            if page.mode == .live, !page.isPlaceholder {
                if let error = view.error, review == nil {
                    headerRow {
                        Notice(
                            message: error,
                            tone: .error,
                            messageIdentifier: "diary.latestError",
                            dismiss: UiAction(
                                String(localized: "diary.common.dismiss"),
                                identifier: "diary.latestError.dismiss",
                            ) { send(.dismissError) },
                        )
                    }
                }
                if let error = view.rowError {
                    headerRow {
                        Notice(
                            message: error,
                            tone: .error,
                            messageIdentifier: "diary.rowActionError",
                            action: UiAction(
                                String(localized: "diary.rowActionError.retry"),
                                identifier: "diary.rowActionError.retry",
                            ) { send(.retryRow) },
                            dismiss: UiAction(
                                String(localized: "diary.rowActionError.dismiss"),
                                identifier: "diary.rowActionError.dismiss",
                            ) { send(.dismissError) },
                        )
                    }
                }
            }
        }
    }

    /// Identifiers are live-only: a preview must never expose a `diary.*`
    /// element, so every identifier in the page builders goes through here.
    private func pageIdentifier(_ page: DayPage, _ identifier: String?) -> String? {
        guard let identifier else { return nil }
        return page.mode == .live ? identifier : nil
    }

    private func headerRow(@ViewBuilder content: () -> some View) -> some View {
        content()
            // The inset-grouped List already insets rows; zero horizontal
            // insets keep the summary as wide as the meal cards.
            .listRowInsets(EdgeInsets(top: Spacing.xs, leading: 0, bottom: Spacing.s, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func dateNavigationRow(_ page: DayPage) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            DiaryEyebrow(
                text: DiaryDayText.eyebrow(page.day.date, compact: usesCompactWidth),
            )
            // Other days already have their date as the title. Keep the
            // line's height so paging between days never shifts the page.
            .opacity(page.isToday ? 1 : 0)
            .accessibilityHidden(!page.isToday)
            if usesAccessibilityLayout {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    dateButton(page)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 0) {
                        previousButton(page)
                        Spacer(minLength: Spacing.m)
                        nextButton(page)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 0) {
                    dateButton(page)
                    Spacer(minLength: Spacing.s)
                    HStack(spacing: Spacing.s) {
                        previousButton(page)
                        nextButton(page)
                    }
                }
            }
        }
        // The List clips each row to its rounded corners, which cut into
        // the first letter of the date at the very edge.
        .padding(.leading, Spacing.l)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.dateNavigation"))
    }

    private func dateButton(_ page: DayPage) -> some View {
        Button {
            send(.openCalendar)
        } label: {
            HStack(spacing: Spacing.s) {
                Text(DiaryDayText.title(page.day.date, isToday: page.isToday))
                    .font(.largeTitle.bold())
                    .foregroundStyle(.primary)
                    .lineLimit(usesAccessibilityLayout ? 2 : 1)
                    .minimumScaleFactor(0.7)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
            }
            .foregroundStyle(.primary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(valueTransition, value: page.day.date)
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.calendar"))
        .accessibilityValue(DiaryDayText.spoken(page.day.date, isToday: page.isToday))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                // `nextDay` is a no-op at Today.
                send(.nextDay)
            case .decrement:
                send(.previousDay)
            @unknown default:
                break
            }
        }
    }

    private func previousButton(_ page: DayPage) -> some View {
        dayNavigationButton(
            page,
            systemImage: "chevron.left",
            label: String(localized: "diary.previousDay"),
            identifier: "diary.previousDay",
            disabled: false,
        ) {
            send(.previousDay)
        }
    }

    private func nextButton(_ page: DayPage) -> some View {
        dayNavigationButton(
            page,
            systemImage: "chevron.right",
            label: String(localized: "diary.nextDay"),
            identifier: "diary.nextDay",
            disabled: page.isToday,
        ) {
            send(.nextDay)
        }
    }

    private func dayNavigationButton(
        _ page: DayPage,
        systemImage: String,
        label: String,
        identifier: String,
        disabled: Bool,
        action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .background(Circle().fill(FamilyPalette.card))
                .overlay(Circle().strokeBorder(FamilyPalette.divider, lineWidth: 1))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
        .accessibilityLabel(label)
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, identifier))
        .help(label)
    }

    private func summaryCard(_ page: DayPage) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .center, spacing: Spacing.s) {
                DiaryEyebrow(text: String(localized: "diary.summary.caloriesEyebrow"))
                    .accessibilityHidden(true)
                Spacer(minLength: Spacing.s)
                if page.isPlaceholder {
                    // Same slot as the macro-mode button, no tap target.
                    Color.clear
                        .frame(minHeight: 44)
                        .accessibilityHidden(true)
                } else {
                    macroModeButton(page)
                }
            }
            summaryBody(page)
        }
        .padding(Spacing.l)
        .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous))
    }

    @ViewBuilder
    private func summaryBody(_ page: DayPage) -> some View {
        let content = VStack(alignment: .leading, spacing: Spacing.m) {
            calorieSummary(page)
            Divider()
            macroRow(page)
        }

        if page.isPlaceholder {
            content
                .redacted(reason: .placeholder)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(localized: "diary.loading"))
                .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.skeleton"))
        } else if voiceOverEnabled {
            // VoiceOver reads one card; with it off the numeric children
            // stay addressable for the native UI tests' AX parsing.
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(page.summary.spoken)
                .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.summary.calories"))
        } else {
            content
                .accessibilityElement(children: .contain)
        }
    }

    private func calorieSummary(_ page: DayPage) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            let layout = usesAccessibilityLayout
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.xs))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Spacing.s))
            layout {
                HeroNumeral(page.summary.eaten)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.opacity)
                    .animation(valueTransition, value: page.summary.eaten)
                if !usesAccessibilityLayout {
                    Spacer(minLength: Spacing.s)
                }
                remainingView(
                    page,
                    identifier: page.isPlaceholder
                        ? nil
                        : pageIdentifier(page, "diary.summary.remaining"),
                )
            }

            // The bar and goal line keep their height while placeholder so
            // the loaded card never changes size.
            ProgressView(value: page.summary.fraction)
                .progressViewStyle(MacroBarStyle(
                    color: page.summary.tone.color,
                    height: 12,
                ))
                .opacity(page.summary.hasTarget ? 1 : 0)
                .accessibilityHidden(!page.summary.hasTarget)
                .accessibilityIdentifier(
                    ifPresent: page.isPlaceholder ? nil : pageIdentifier(page, "diary.summary.progress"),
                )
            if page.summary.hasTarget {
                Text(page.summary.target)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // Keep the caption's line in the layout for a target-less day.
                Text(verbatim: " ")
                    .font(.caption)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(
            ifPresent: page.isPlaceholder ? nil : pageIdentifier(page, "diary.summary.calories"),
        )
    }

    @ViewBuilder
    private func remainingView(
        _ page: DayPage,
        identifier: String?,
    ) -> some View {
        if page.isPlaceholder {
            Text("0")
                .numeral(.subheadline, weight: .semibold)
                .redacted(reason: .placeholder)
        } else if page.summary.hasTarget {
            Text(page.summary.status)
                .numeral(.subheadline, weight: .semibold)
                .foregroundStyle(page.summary.isOver ? FamilyPalette.overText : FamilyPalette.accentInk)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
                .animation(valueTransition, value: page.summary.eaten)
                .accessibilityLabel(page.summary.spokenStatus)
                .accessibilityIdentifier(ifPresent: identifier)
        }
    }

    @ViewBuilder
    private func macroRow(_ page: DayPage) -> some View {
        let plate = summaryPlate(page)
        let legend = macroLegend(page)
        if usesAccessibilityLayout {
            VStack(alignment: .leading, spacing: Spacing.m) {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    plate
                    Spacer(minLength: 0)
                }
                legend
            }
        } else {
            HStack(alignment: .center, spacing: Spacing.m) {
                plate
                legend
            }
        }
    }

    private func summaryPlate(_ page: DayPage) -> some View {
        DiarySummaryPlate(size: usesAccessibilityLayout ? 116 : 136) {
            let ringoSize: CGFloat = usesAccessibilityLayout ? 88 : 120
            if page.isPlaceholder {
                Circle()
                    .fill(FamilyPalette.track)
                    .frame(width: ringoSize, height: ringoSize)
            } else {
                RingoView(
                    pose: page.mode == .live && view.celebrating ? .celebrate : page.summary.pose.ringo,
                    size: ringoSize,
                    ring: page.summary.ring,
                    body: page.summary.overKcal > 0
                        ? .fat(CalorieStatus.ringoFat(overKcal: page.summary.overKcal)) : .normal,
                )
            }
        }
    }

    private func macroLegend(_ page: DayPage) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            ForEach(page.summary.macros, id: \.kind) { macro in
                macroLegendRow(page, macro)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func macroLegendRow(_ page: DayPage, _ macro: MacroView) -> some View {
        let current = view.percent ? macro.percent : macro.grams
        let target = view.percent ? "" : macro.targetGrams.map { " / \($0) g" } ?? ""
        return HStack(alignment: .center, spacing: Spacing.s) {
            MacroDot(color: macro.kind.color)
            Text(macro.label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(current)
                    .numeral(.subheadline, weight: .bold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityHidden(true)
                Text(target)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityHidden(true)
            }
        }
        .redacted(reason: page.isPlaceholder ? .placeholder : [])
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(macro.label), \(current)\(target)")
        .accessibilityIdentifier(ifPresent: page.isPlaceholder ? nil : pageIdentifier(
            page,
            "diary.summary.\(macro.kind.code)",
        ))
    }

    private var macroModeText: String {
        view.percent
            ? String(localized: "diary.macroMode.percent")
            : String(localized: "diary.macroMode.grams")
    }

    @ViewBuilder
    private func macroModeButton(_ page: DayPage) -> some View {
        let button = Button {
            send(.toggleMacroMode)
        } label: {
            HStack(spacing: Spacing.xs) {
                Text(macroModeText)
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption2.weight(.semibold))
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.summary.macroMode"))
        .accessibilityLabel(
            String(format: String(localized: "diary.macroMode.accessibilityLabel"), macroModeText),
        )
        .accessibilityHint(String(localized: "diary.macroMode.hint"))

        if page.mode == .live {
            button.sensoryFeedback(.selection, trigger: view.percent)
        } else {
            button
        }
    }

    private func mealSection(_ page: DayPage, section: DiarySectionView) -> some View {
        Section {
            if let slot = section.slot {
                mealHeroRow(page, section, slot: slot)
            } else {
                unslottedSectionHeader(section)
            }
            if section.rows.isEmpty {
                emptySlotRow(page, section)
            } else {
                ForEach(section.rows, id: \.id) { log in
                    logRow(page, log)
                }
            }
            if let slot = section.slot {
                addFoodRow(page, slot, title: section.title)
            }
        }
    }

    private func placeholderMealSection(_ slot: SlotChoice) -> some View {
        Section {
            hero(slot: slot.slot) {
                DiaryMealHeroText(
                    isPlaceholder: true, slot: slot.slot, title: slot.label, calories: "0 kcal",
                    macros: macroLine(["0", "0", "0"]), spokenMacros: nil,
                )
                .accessibilityElement(children: .ignore)
            }
            .accessibilityHidden(true)
            .accessibilityRepresentation { EmptyView() }
            placeholderLogRow
            VStack(spacing: 0) {
                Divider()
                Text(String(localized: "diary.addFood"))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .redacted(reason: .placeholder)
            .accessibilityHidden(true)
            .diaryCardRow()
        }
    }

    private var placeholderLogRow: some View {
        NutritionSummaryRow(title: "", trailing: "0 kcal", trailingDetail: "0 g")
            .redacted(reason: .placeholder)
            .frame(minHeight: 44)
            .accessibilityHidden(true)
            .diaryCardRow()
    }

    private func macroLine(_ macros: [String], compact: Bool = false) -> String? {
        guard macros.count == 3 else { return nil }
        let format = switch (view.percent, compact) {
        case (false, false): String(localized: "diary.section.macros")
        case (false, true): String(localized: "diary.section.macros.compact")
        case (true, false): String(localized: "diary.section.macros.percent")
        case (true, true): String(localized: "diary.section.macros.compact.percent")
        }
        return String(format: format, macros[0], macros[1], macros[2])
    }

    private func mealHeroRow(_ page: DayPage, _ section: DiarySectionView, slot: MealSlot) -> some View {
        hero(slot: slot) {
            DiaryMealHeroText(
                slot: slot,
                title: section.title,
                calories: section.kcal,
                macros: macroLine(section.macros, compact: usesCompactWidth),
                spokenMacros: macroLine(section.macros),
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.section.\(slot.code)"))
        }
    }

    @ViewBuilder
    private func hero(slot: MealSlot, @ViewBuilder text: () -> some View) -> some View {
        if usesAccessibilityLayout {
            VStack(spacing: 0) {
                DiaryMealArt(slot: slot)
                    .frame(height: 88)
                    .clipped()
                text()
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(FamilyPalette.card)
        } else {
            text()
                .environment(\.colorScheme, slot.hasNightArt ? .dark : colorScheme)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(
                    DiaryMealArtBackground(slot: slot)
                        .environment(\.colorScheme, slot.hasNightArt ? .dark : colorScheme),
                )
        }
    }

    private func unslottedSectionHeader(_ section: DiarySectionView) -> some View {
        // The header is the first row of its section, so the inset-grouped
        // List masks its top corners with the same radius as meal hero rows.
        HStack(spacing: 0) {
            Text(String(localized: "diary.unslotted"))
                .font(.headline)
            Spacer()
            Text(section.kcal)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        }
        .foregroundStyle(.primary)
        .padding(Spacing.l)
        .listRowInsets(EdgeInsets())
        .listRowBackground(FamilyPalette.card)
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func logRow(_ page: DayPage, _ log: DiaryRowView) -> some View {
        let isHighlighted = page.mode == .live && view.highlighted == log.id
        if page.mode == .live {
            logRowButton(page, log, isHighlighted: isHighlighted)
                .id(log.id)
                .diaryCardRow()
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if !log.busy {
                        Button(role: .destructive) {
                            send(.deleteLog(log.id))
                        } label: {
                            Label(String(localized: "diary.row.delete"), systemImage: "trash")
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("diary.log.delete.\(log.id)")
                    }
                }
        } else {
            logRowButton(page, log, isHighlighted: isHighlighted)
                .diaryCardRow()
        }
    }

    private func logRowButton(
        _ page: DayPage,
        _ log: DiaryRowView,
        isHighlighted: Bool,
    ) -> some View {
        // Only the live page can be beside the open editor; previews
        // must not show a selection for a day they are not showing.
        let isSelected = page.mode == .live && selectedLogID == log.id
        let label = logRowLabel(log)
            .background {
                if page.mode == .live {
                    // Fills the label; the pager rejects row touches by
                    // querying these markers live at touch time.
                    DiaryLogRowMarker()
                }
            }
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: CornerRadius.small)
                    .fill(Color.accentColor)
                    .opacity(isHighlighted ? 0.2 : 0)
                    .padding(.horizontal, -Spacing.s)
            }
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: CornerRadius.small)
                        .fill(Color.accentColor.opacity(0.12))
                        .padding(.horizontal, -Spacing.s)
                }
            }
            .overlay {
                if isHighlighted, differentiateWithoutColor {
                    RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                        .stroke(Color.accentColor, lineWidth: 1)
                        .padding(.horizontal, -Spacing.s)
                }
            }
            .animation(valueTransition, value: isHighlighted)
            .opacity(!log.busy ? 1 : 0.55)
        return Group {
            if page.mode == .live {
                ExpandingMenuRow {
                    send(.openLog(log.id))
                } label: {
                    label
                } menu: {
                    logRowMenu(page, log)
                }
            } else {
                Button {
                    send(.openLog(log.id))
                } label: {
                    label
                }
                // Adds no dimming of its own, so a preview matches the
                // live page that replaces it.
                .buttonStyle(PressReportingButtonStyle(isPressed: .constant(false)))
            }
        }
        .disabled(log.busy)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            [log.name, log.detail, log.kcal].joined(separator: ", "),
        )
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.log.\(log.id)"))
        .accessibilityValue(
            isHighlighted ? String(localized: "diary.log.justLogged") : "",
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityActions {
            if page.mode == .live, !log.busy {
                logRowTransferActions(page, log)
            }
        }
    }

    /// A logged row: an 8 pt dominant-macro dot, the food name and its
    /// quantity, and the kcal as a semibold numeral.
    private func logRowLabel(_ log: DiaryRowView) -> some View {
        HStack(alignment: .center, spacing: Spacing.s) {
            Circle()
                .fill(log.dominant?.color ?? .clear)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(log.name)
                    .fixedSize(horizontal: false, vertical: true)
                if !log.detail.isEmpty {
                    Text(log.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Spacing.s)
            if log.busy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text(log.kcal)
                    .numeral(.subheadline, weight: .semibold)
            }
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private func logRowMenu(_ page: DayPage, _ log: DiaryRowView) -> some View {
        if !log.busy {
            Button {
                send(.openLog(log.id))
            } label: {
                Label(String(localized: "diary.row.edit"), systemImage: "pencil")
            }
            .accessibilityIdentifier("diary.edit.\(log.id)")

            logRowTransferActions(page, log)

            Button(role: .destructive) {
                send(.deleteLog(log.id))
            } label: {
                Label(String(localized: "diary.row.delete"), systemImage: "trash")
            }
            .accessibilityIdentifier("diary.delete.\(log.id)")
        }
    }

    @ViewBuilder
    private func logRowTransferActions(_ page: DayPage, _ log: DiaryRowView) -> some View {
        let own = page.day.sections.first { $0.rows.contains { $0.id == log.id } }?.slot
        let moveTargets = view.slots.filter { $0.slot != own }
        if !moveTargets.isEmpty {
            Section(String(localized: "diary.row.moveTo")) {
                ForEach(moveTargets, id: \.slot) { slot in
                    Button {
                        send(.moveLog(id: log.id, slot: slot.slot))
                    } label: {
                        Text(slot.label)
                    }
                    .accessibilityLabel(String(
                        format: String(localized: "diary.row.moveTo.slot"),
                        slot.label,
                    ))
                    .accessibilityIdentifier("diary.move.\(log.id).\(slot.slot.code)")
                }
            }
        }

        if log.canCopy {
            Section(String(localized: "diary.row.copyTo")) {
                Button(
                    String(localized: "diary.today"),
                    systemImage: "doc.on.doc",
                ) {
                    send(.copyLogToToday(log.id))
                }
                .accessibilityLabel(String(localized: "diary.row.copyToToday"))
                .accessibilityIdentifier("diary.copy.\(log.id)")
            }
        }
    }

    private func emptySlotRow(_ page: DayPage, _ section: DiarySectionView) -> some View {
        Group {
            if section.latest != nil, let slot = section.slot {
                Button {
                    send(.dismissError)
                    reviewedSlot = slot
                } label: {
                    Label(String(localized: "diary.latest.button"), systemImage: "clock.arrow.circlepath")
                }
                .disabled(section.copying)
                .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.latest.\(slot.code)"))
            } else {
                Text(String(localized: "diary.slot.empty"))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, Spacing.xs)
            }
        }
        .frame(minHeight: 44, alignment: .leading)
        .diaryCardRow()
    }

    private func addFoodRow(_ page: DayPage, _ slot: MealSlot, title: String) -> some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                send(.addFood(slot))
            } label: {
                Label(String(localized: "diary.addFood"), systemImage: "plus")
                    .foregroundStyle(FamilyPalette.accentInk)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel("\(String(localized: "diary.addFood")), \(title)")
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.addFood.\(slot.code)"))
        }
        .diaryCardRow()
    }
}

private extension View {
    func diaryCardRow() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: Spacing.l, bottom: 0, trailing: Spacing.l))
            .listRowBackground(FamilyPalette.card)
            .listRowSeparator(.hidden)
    }
}

// MARK: - Diary views

/// The small uppercase label above a title (design-spec.md §4).
private struct DiaryEyebrow: View {
    let text: String

    var body: some View {
        Text(text)
            .tracking(0.5)
            .textCase(.uppercase)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

/// Ringo's stage on the summary card: `plate`, radius 28 at 120+ and 20 below.
private struct DiarySummaryPlate<Content: View>: View {
    let size: CGFloat
    private let content: Content

    init(size: CGFloat, @ViewBuilder content: () -> Content) {
        self.size = size
        self.content = content()
    }

    private var radius: CGFloat {
        size >= 120 ? CornerRadius.plateLarge : CornerRadius.plateSmall
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(FamilyPalette.plate)
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.black.opacity(0.08), lineWidth: 0.5)
            content
        }
        .frame(width: size, height: size)
    }
}

private extension MealSlot {
    var hasNightArt: Bool {
        self == .dinner || self == .lateNightSnack
    }
}

/// The meal slot artwork drawn behind a meal hero row.
private struct DiaryMealArt: View {
    let slot: MealSlot

    private var assetName: String {
        switch slot {
        case .breakfast: "breakfast"
        case .lunch: "lunch"
        case .dinner: "dinner"
        case .snack: "snacks"
        case .lateNightSnack: "late-night-snack"
        }
    }

    private var imageAspect: CGFloat {
        switch slot {
        case .breakfast: 3432.0 / 364.0
        case .lunch: 3432.0 / 382.0
        case .dinner: 3432.0 / 380.0
        case .snack: 3434.0 / 374.0
        case .lateNightSnack: 3432.0 / 382.0
        }
    }

    private var focusX: CGFloat {
        switch slot {
        case .breakfast: 0.13
        case .lunch: 0.50
        case .dinner: 0.47
        case .snack: 0.82
        case .lateNightSnack: 0.73
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let containerWidth = geometry.size.width
            let containerHeight = geometry.size.height
            let overscan: CGFloat = 8
            let renderedHeight = max(containerHeight, containerWidth / imageAspect) + overscan
            let renderedWidth = renderedHeight * imageAspect
            let focusedLeading = containerWidth / 2 - focusX * renderedWidth
            let leadingOffset = min(0, max(focusedLeading, containerWidth - renderedWidth))
            let verticalOffset = (containerHeight - renderedHeight) / 2

            Image(decorative: assetName)
                .resizable()
                .scaledToFill()
                .frame(width: renderedWidth, height: renderedHeight)
                .offset(x: leadingOffset, y: verticalOffset)
                .frame(width: containerWidth, height: containerHeight, alignment: .topLeading)
                .clipped()
                .accessibilityHidden(true)
        }
        .accessibilityHidden(true)
    }
}

/// The meal art under the hero copy, fading into the card instead of the old
/// black scrim (design-spec.md §1).
private struct DiaryMealArtBackground: View {
    let slot: MealSlot

    var body: some View {
        DiaryMealArt(slot: slot)
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: FamilyPalette.card.opacity(0), location: 0),
                        .init(color: FamilyPalette.card.opacity(0.85), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom,
                )
                .allowsHitTesting(false)
            }
    }
}

private struct DiaryMealHeroText: View {
    var isPlaceholder = false
    let slot: MealSlot
    let title: String
    let calories: String
    let macros: String?
    let spokenMacros: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            AdaptiveLabeledRow(
                usesAccessibilityLayout,
                horizontal: {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        titleText
                        Spacer(minLength: Spacing.s)
                        caloriesLabel
                    }
                },
                vertical: {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        titleText
                        caloriesLabel
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                },
            )
            if let macros {
                Text(macros)
                    .numeral(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityLabel(spokenMacros ?? macros)
                    .accessibilityIdentifier(
                        ifPresent: !isPlaceholder ? "diary.section.macros.\(slot.code)" : nil,
                    )
                    .accessibilityHidden(isPlaceholder)
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .bottomLeading)
        .redacted(reason: isPlaceholder ? .placeholder : [])
    }

    private var titleText: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHidden(isPlaceholder)
    }

    private var caloriesLabel: some View {
        Text(calories)
            .numeral(.subheadline, weight: .semibold)
            .foregroundStyle(.primary)
            .accessibilityHidden(isPlaceholder)
    }
}

/// A row that grows slightly while pressed, taps to `action` and opens `menu`
/// on a long press. `.contextMenu` would shrink the row as soon as a touch rests
/// on it, and a `Menu` hides its own label while open, so an invisible `Menu`
/// lies over the visible row.
private struct ExpandingMenuRow<Label: View, MenuItems: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @ViewBuilder let menu: MenuItems

    @State private var isPressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    private var showsPress: Bool {
        isPressed && isEnabled
    }

    var body: some View {
        label
            .background {
                if showsPress, reduceMotion {
                    RoundedRectangle(cornerRadius: CornerRadius.small)
                        .fill(Color.accentColor.opacity(0.12))
                        .padding(.horizontal, -Spacing.s)
                }
            }
            .scaleEffect(showsPress && !reduceMotion ? 1.02 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: Motion.standard), value: showsPress)
            .accessibilityHidden(true)
            .overlay {
                Menu {
                    menu
                } label: {
                    Color.clear.contentShape(Rectangle())
                } primaryAction: {
                    action()
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .menuOrder(.fixed)
                .buttonStyle(PressReportingButtonStyle(isPressed: $isPressed))
            }
    }
}

private struct PressReportingButtonStyle: ButtonStyle {
    @Binding var isPressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, pressed in isPressed = pressed }
    }
}
