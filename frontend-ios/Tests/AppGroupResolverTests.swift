@testable import CalCo
import Foundation
import Testing

final class AppGroupResolverTests {
    private let configured = "group.dev.calco.CalCo"

    @Test func xcodeSignedGroupIsKept() {
        #expect(
            AppGroupResolver.resolve(configured: configured, entitledGroups: [configured], teamID: "ABCDE12345") ==
                configured,
        )
    }

    @Test func noProfileFallsBackToConfigured() {
        #expect(AppGroupResolver.resolve(configured: configured, entitledGroups: nil, teamID: nil) == configured)
    }

    @Test func missingConfiguredGroupIsNil() {
        #expect(AppGroupResolver.resolve(configured: nil, entitledGroups: ["group.x"], teamID: "T") == nil)
        #expect(AppGroupResolver.resolve(configured: "", entitledGroups: ["group.x"], teamID: "T") == nil)
    }

    /// The app's profile carries the shared group and its own default group
    /// `group.<bundle id>.<team>`, where GatePass rewrote the bundle id to
    /// `dev.calco.CalCo.<team>`.
    @Test func sideloadedAppPicksSharedGroupNotPerBundleDefault() {
        let groups = ["group.dev.calco.CalCo.TEAM123456.TEAM123456", "group.dev.calco.CalCo.TEAM123456"]
        #expect(
            AppGroupResolver.resolve(configured: configured, entitledGroups: groups, teamID: "TEAM123456") ==
                "group.dev.calco.CalCo.TEAM123456",
        )
    }

    @Test func sideloadedWidgetPicksSameSharedGroup() {
        let groups = ["group.dev.calco.CalCo.TEAM123456.Widget.TEAM123456", "group.dev.calco.CalCo.TEAM123456"]
        #expect(
            AppGroupResolver.resolve(configured: configured, entitledGroups: groups, teamID: "TEAM123456") ==
                "group.dev.calco.CalCo.TEAM123456",
        )
    }

    @Test func unavailableNameUsesLowestNumberedVariant() {
        let groups = ["group.dev.calco.CalCo.T.T", "group.dev.calco.CalCo.T.4", "group.dev.calco.CalCo.T.2"]
        #expect(
            AppGroupResolver.resolve(configured: configured, entitledGroups: groups, teamID: "T") ==
                "group.dev.calco.CalCo.T.2",
        )
    }

    @Test func unrecognisedProfileFallsBackToConfigured() {
        #expect(
            AppGroupResolver.resolve(configured: configured, entitledGroups: ["group.other"], teamID: "T") ==
                configured,
        )
    }

    @Test func parsesEntitlementsFromSignedProfileBytes() throws {
        let plist: [String: Any] = [
            "TeamIdentifier": ["FALLBACK00"],
            "Entitlements": [
                "com.apple.security.application-groups": ["group.dev.calco.CalCo.TEAM123456"],
                "com.apple.developer.team-identifier": "TEAM123456",
            ],
        ]
        let xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let cmsWrapped = Data([0x30, 0x82, 0x00, 0x3C]) + xml + Data([0x00, 0xA0, 0x82])

        #expect(
            ProvisioningEntitlements(profileData: cmsWrapped) ==
                ProvisioningEntitlements(applicationGroups: ["group.dev.calco.CalCo.TEAM123456"], teamID: "TEAM123456"),
        )
    }

    @Test func profileWithoutPlistIsNil() {
        #expect(ProvisioningEntitlements(profileData: Data("not a profile".utf8)) == nil)
    }
}
