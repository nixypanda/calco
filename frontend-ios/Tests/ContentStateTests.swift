@testable import CalCo
import Foundation
import Testing

final class ContentStateTests {
    // MARK: - Defaults

    @Test func legacyCallSitesKeepDefaults() {
        let failed = ContentState.Kind.failed(message: "Could not load", retry: nil)
        #expect(failed.mascot == nil)

        let empty = ContentState.Kind.empty(
            title: "Nothing yet",
            message: nil,
            systemImage: "tray",
            action: nil,
        )
        #expect(empty.mascot == nil)
    }

    @Test func mascotIsExposed() {
        let failed = ContentState.Kind.failed(
            message: "Could not load",
            retry: nil,
            mascot: .unreachable,
            title: "Can't reach your server",
        )
        #expect(failed.mascot == .unreachable)

        let empty = ContentState.Kind.empty(
            title: "Nothing yet",
            message: nil,
            systemImage: "tray",
            action: nil,
            mascot: .empty,
        )
        #expect(empty.mascot == .empty)
    }

    // MARK: - Placement

    @Test func regionDrawsTheMascotAndRowIgnoresIt() {
        let region = ContentState(
            kind: .failed(message: "m", retry: nil, mascot: .forbidden),
            placement: .region,
        )
        #expect(region.artwork == .mascot(.forbidden))

        let row = ContentState(
            kind: .failed(message: "m", retry: nil, mascot: .forbidden),
            placement: .row,
        )
        #expect(row.artwork == .warning)

        let rowEmpty = ContentState(
            kind: .empty(title: "t", message: nil, systemImage: "s", action: nil, mascot: .empty),
            placement: .row,
        )
        #expect(rowEmpty.artwork == .unavailable)
    }

    @Test func standardArtworkReturnsWithoutAMascot() {
        #expect(ContentState(kind: .failed(message: "m", retry: nil)).artwork == .warning)
        #expect(
            ContentState(kind: .empty(title: "t", message: nil, systemImage: "s", action: nil)).artwork ==
                .unavailable,
        )
        #expect(ContentState(kind: .loading(message: "Loading")).artwork == nil)
    }

    // MARK: - Identifier routing

    @Test func identifierFollowsTheTextNode() {
        #expect(
            ContentState(kind: .loading(message: "Loading"), messageIdentifier: "library.loading")
                .identifierTarget ==
                .message,
        )
        #expect(
            ContentState(
                kind: .loading(message: "Loading"),
                placement: .row,
                messageIdentifier: "settings.apiKeys.loading",
            ).identifierTarget ==
                .message,
        )
        #expect(
            ContentState(kind: .failed(message: "m", retry: nil), messageIdentifier: "diary.error")
                .identifierTarget ==
                .message,
        )
        #expect(
            ContentState(
                kind: .empty(title: "t", message: "m", systemImage: "s", action: nil),
                messageIdentifier: "meals.list.empty",
            ).identifierTarget ==
                .description,
        )
        #expect(
            ContentState(
                kind: .empty(title: "t", message: nil, systemImage: "s", action: nil),
                messageIdentifier: "library.empty",
            ).identifierTarget ==
                .title,
        )
        #expect(ContentState(kind: .failed(message: "m", retry: nil)).identifierTarget == nil)
    }

    // MARK: - Headline

    @Test func headlineWithoutAMascotKeepsTheWarningArtwork() {
        let state = ContentState(kind: .failed(message: "m", retry: nil, title: "Headline"))
        #expect(state.artwork == .warning)
    }

    // MARK: - Status colour

    @Test func warningIconUsesTheDangerToken() {
        PaletteTestSupport.assertColor(
            ContentState(kind: .failed(message: "m", retry: nil)).warningIconColor,
            light: 0xBE2832,
            dark: 0xFF8A98,
        )
    }
}
