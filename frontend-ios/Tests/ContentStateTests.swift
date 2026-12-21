@testable import CalCo
import XCTest

final class ContentStateTests: XCTestCase {
    // MARK: - Defaults

    func testLegacyCallSitesKeepDefaults() {
        let failed = ContentState.Kind.failed(message: "Could not load", retry: nil)
        XCTAssertNil(failed.mascot)
        XCTAssertNil(failed.title)

        let empty = ContentState.Kind.empty(
            title: "Nothing yet",
            message: nil,
            systemImage: "tray",
            action: nil,
        )
        XCTAssertNil(empty.mascot)
    }

    func testMascotAndHeadlineAreExposed() {
        let failed = ContentState.Kind.failed(
            message: "Could not load",
            retry: nil,
            mascot: .unreachable,
            title: "Can't reach your server",
        )
        XCTAssertEqual(failed.mascot, .unreachable)
        XCTAssertEqual(failed.title, "Can't reach your server")

        let empty = ContentState.Kind.empty(
            title: "Nothing yet",
            message: nil,
            systemImage: "tray",
            action: nil,
            mascot: .empty,
        )
        XCTAssertEqual(empty.mascot, .empty)
    }

    // MARK: - Placement

    func testRegionDrawsTheMascotAndRowIgnoresIt() {
        let region = ContentState(
            kind: .failed(message: "m", retry: nil, mascot: .forbidden),
            placement: .region,
        )
        XCTAssertEqual(region.artwork, .mascot(.forbidden))

        let row = ContentState(
            kind: .failed(message: "m", retry: nil, mascot: .forbidden),
            placement: .row,
        )
        XCTAssertEqual(row.artwork, .warning)

        let rowEmpty = ContentState(
            kind: .empty(title: "t", message: nil, systemImage: "s", action: nil, mascot: .empty),
            placement: .row,
        )
        XCTAssertEqual(rowEmpty.artwork, .unavailable)
    }

    func testStandardArtworkReturnsWithoutAMascot() {
        XCTAssertEqual(ContentState(kind: .failed(message: "m", retry: nil)).artwork, .warning)
        XCTAssertEqual(
            ContentState(kind: .empty(title: "t", message: nil, systemImage: "s", action: nil)).artwork,
            .unavailable,
        )
        XCTAssertNil(ContentState(kind: .loading(message: "Loading")).artwork)
    }

    // MARK: - Identifier routing

    func testIdentifierFollowsTheTextNode() {
        XCTAssertEqual(
            ContentState(kind: .loading(message: "Loading"), messageIdentifier: "library.loading")
                .identifierTarget,
            .message,
        )
        XCTAssertEqual(
            ContentState(
                kind: .loading(message: "Loading"),
                placement: .row,
                messageIdentifier: "settings.apiKeys.loading",
            ).identifierTarget,
            .message,
        )
        XCTAssertEqual(
            ContentState(kind: .failed(message: "m", retry: nil), messageIdentifier: "diary.error")
                .identifierTarget,
            .message,
        )
        XCTAssertEqual(
            ContentState(
                kind: .empty(title: "t", message: "m", systemImage: "s", action: nil),
                messageIdentifier: "meals.list.empty",
            ).identifierTarget,
            .description,
        )
        XCTAssertEqual(
            ContentState(
                kind: .empty(title: "t", message: nil, systemImage: "s", action: nil),
                messageIdentifier: "library.empty",
            ).identifierTarget,
            .title,
        )
        XCTAssertNil(ContentState(kind: .failed(message: "m", retry: nil)).identifierTarget)
    }

    // MARK: - Headline

    func testTitleIsOnlyCarriedByFailures() {
        XCTAssertEqual(
            ContentState.Kind.failed(message: "m", retry: nil, title: "Headline").title,
            "Headline",
        )
        XCTAssertNil(ContentState.Kind.loading(message: "Loading").title)
    }

    func testTitleRendersWithoutAMascot() {
        let state = ContentState(kind: .failed(message: "m", retry: nil, title: "Headline"))
        XCTAssertEqual(state.kind.title, "Headline")
        XCTAssertEqual(state.artwork, .warning)
    }

    // MARK: - Status colour

    func testWarningIconUsesTheDangerToken() {
        PaletteTestSupport.assertColor(
            ContentState(kind: .failed(message: "m", retry: nil)).warningIconColor,
            light: 0xBE2832,
            dark: 0xFF8A98,
        )
    }
}
