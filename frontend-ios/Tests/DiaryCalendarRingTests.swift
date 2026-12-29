@testable import CalCo
import SwiftUI
import Testing

@MainActor
final class DiaryCalendarRingTests {
    @Test func ringArcsZeroTotalProducesNoSegments() {
        #expect(MacroRing<EmptyView>.arcs([], gapDegrees: 6).isEmpty)
        #expect(MacroRing<EmptyView>.arcs([0, 0, 0], gapDegrees: 6).isEmpty)
        #expect(MacroRing<EmptyView>.arcs([-5, .nan, 0], gapDegrees: 6).isEmpty)
    }

    @Test func ringArcsSingleSegmentIsFullCircleWithoutGap() {
        let arcs = MacroRing<EmptyView>.arcs([10], gapDegrees: 6)
        #expect(arcs.count == 1)
        #expect(abs(arcs[0].start - -90) <= 0.0001)
        #expect(abs(arcs[0].end - 270) <= 0.0001)
        #expect(abs(arcs[0].end - arcs[0].start - 360) <= 0.0001)
    }

    @Test func ringArcsThreeSegmentsShareGapsProportionally() {
        let arcs = MacroRing<EmptyView>.arcs([1, 1, 1], gapDegrees: 6)
        #expect(arcs.count == 3)
        let expected: [(start: Double, end: Double)] = [
            (-90, 24),
            (30, 144),
            (150, 264),
        ]
        for (arc, value) in zip(arcs, expected) {
            #expect(abs(arc.start - value.start) <= 0.0001)
            #expect(abs(arc.end - value.end) <= 0.0001)
        }
    }

    @Test func ringArcsIgnoredValuesKeepProportionsAndGaps() {
        let arcs = MacroRing<EmptyView>.arcs([-5, .nan, .infinity, 10, 20], gapDegrees: 6)
        #expect(arcs.count == 2)
        #expect(abs(arcs[0].start - -90) <= 0.0001)
        #expect(abs(arcs[0].end - 26) <= 0.0001)
        #expect(abs(arcs[1].start - 32) <= 0.0001)
        #expect(abs(arcs[1].end - 264) <= 0.0001)
    }
}
