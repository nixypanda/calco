import CalCoCore
import SwiftUI

struct DiaryDay: View {
    let view: DiaryView
    /// Whether something covers the day, so a drag can't turn it.
    let isCovered: Bool
    /// The row open beside the day in the two-pane layout, if any.
    let selectedLogID: String?
    let onOpenSettings: (SettingsTarget) -> Void
    /// `nil` beside a pane that already shows nutrition.
    let onOpenNutrition: (() -> Void)?
    let send: @MainActor (DiaryEvent) -> Void

    @Environment(AppCore.self) private var core
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) var differentiateWithoutColor
    @Environment(\.accessibilityVoiceOverEnabled) var voiceOverEnabled
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.layoutDirection) var layoutDirection

    @State var pager = PagerState()
    @State var pagerHandle = DiaryPagerGestureHandle()
    @State var reviewedSlot: MealSlot?

    /// The core lists the day before, this one, and the day after unless that is in the future.
    var current: DayView {
        view.days[1]
    }

    var previous: DayView? {
        view.days.first
    }

    var next: DayView? {
        view.days.count > 2 ? view.days[2] : nil
    }

    var valueTransition: Animation? {
        reduceMotion ? nil : .easeInOut(duration: Motion.standard)
    }

    var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    /// Short copy for phone-width and accessibility layouts.
    var usesCompactWidth: Bool {
        horizontalSizeClass == .compact || usesAccessibilityLayout
    }

    var review: (slot: DiarySectionView, latest: LatestView)? {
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
                            onOpenSettings(.goals)
                        } label: {
                            Label(String(localized: "diary.editGoals"), systemImage: "target")
                        }
                        .accessibilityIdentifier("diary.editGoals")
                        Button {
                            onOpenSettings(.mealSlots)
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
}
