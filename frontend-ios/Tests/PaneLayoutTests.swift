@testable import CalCo
import Foundation
import Testing

final class PaneLayoutTests {
    @Test func testResolve() {
        let cases: [(CGFloat, Bool, Bool, PaneLayout)] = [
            (375, false, false, .stack),
            (834, true, false, .sidebar),
            (1032, true, false, .sidebar),
            (1059, true, false, .sidebar),
            (1060, true, false, .twoPane),
            (1060, true, true, .stack),
            (1080, true, false, .twoPane),
            (1180, true, false, .twoPane),
            (1180, true, true, .stack),
            (956, true, false, .sidebar),
        ]
        for (width, isRegular, isAccessibilitySize, expected) in cases {
            #expect(
                PaneLayout.resolve(
                    width: width,
                    isRegular: isRegular,
                    isAccessibilitySize: isAccessibilitySize,
                ) ==
                    expected,
                "\(width) regular=\(isRegular) accessibility=\(isAccessibilitySize)",
            )
        }
    }
}
