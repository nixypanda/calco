@testable import CalCo
import XCTest

final class AppGroupResolverTests: XCTestCase {
    private let configured = "group.dev.calco.CalCo"

    func testXcodeSignedGroupIsKept() {
        XCTAssertEqual(
            AppGroupResolver.resolve(configured: configured, entitledGroups: [configured], teamID: "ABCDE12345"),
            configured,
        )
    }

    func testNoProfileFallsBackToConfigured() {
        XCTAssertEqual(AppGroupResolver.resolve(configured: configured, entitledGroups: nil, teamID: nil), configured)
    }

    func testMissingConfiguredGroupIsNil() {
        XCTAssertNil(AppGroupResolver.resolve(configured: nil, entitledGroups: ["group.x"], teamID: "T"))
        XCTAssertNil(AppGroupResolver.resolve(configured: "", entitledGroups: ["group.x"], teamID: "T"))
    }

    /// The app's profile carries the shared group and its own default group
    /// `group.<bundle id>.<team>`, where GatePass rewrote the bundle id to
    /// `dev.calco.CalCo.<team>`.
    func testSideloadedAppPicksSharedGroupNotPerBundleDefault() {
        let groups = ["group.dev.calco.CalCo.TEAM123456.TEAM123456", "group.dev.calco.CalCo.TEAM123456"]
        XCTAssertEqual(
            AppGroupResolver.resolve(configured: configured, entitledGroups: groups, teamID: "TEAM123456"),
            "group.dev.calco.CalCo.TEAM123456",
        )
    }

    func testSideloadedWidgetPicksSameSharedGroup() {
        let groups = ["group.dev.calco.CalCo.TEAM123456.Widget.TEAM123456", "group.dev.calco.CalCo.TEAM123456"]
        XCTAssertEqual(
            AppGroupResolver.resolve(configured: configured, entitledGroups: groups, teamID: "TEAM123456"),
            "group.dev.calco.CalCo.TEAM123456",
        )
    }

    func testUnavailableNameUsesLowestNumberedVariant() {
        let groups = ["group.dev.calco.CalCo.T.T", "group.dev.calco.CalCo.T.4", "group.dev.calco.CalCo.T.2"]
        XCTAssertEqual(
            AppGroupResolver.resolve(configured: configured, entitledGroups: groups, teamID: "T"),
            "group.dev.calco.CalCo.T.2",
        )
    }

    func testUnrecognisedProfileFallsBackToConfigured() {
        XCTAssertEqual(
            AppGroupResolver.resolve(configured: configured, entitledGroups: ["group.other"], teamID: "T"),
            configured,
        )
    }

    func testParsesEntitlementsFromSignedProfileBytes() throws {
        let plist: [String: Any] = [
            "TeamIdentifier": ["FALLBACK00"],
            "Entitlements": [
                "com.apple.security.application-groups": ["group.dev.calco.CalCo.TEAM123456"],
                "com.apple.developer.team-identifier": "TEAM123456",
            ],
        ]
        let xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let cmsWrapped = Data([0x30, 0x82, 0x00, 0x3C]) + xml + Data([0x00, 0xA0, 0x82])

        XCTAssertEqual(
            ProvisioningEntitlements(profileData: cmsWrapped),
            ProvisioningEntitlements(applicationGroups: ["group.dev.calco.CalCo.TEAM123456"], teamID: "TEAM123456"),
        )
    }

    func testProfileWithoutPlistIsNil() {
        XCTAssertNil(ProvisioningEntitlements(profileData: Data("not a profile".utf8)))
    }
}
