import Foundation

/// Resolves the App Group the app and widget actually hold at runtime.
///
/// Xcode-signed builds carry the configured group (`CALCOAppGroup`) verbatim.
/// Free-account sideloaders built on Impactor (GatePass, Impactor itself)
/// re-sign with the installing Apple ID and register the group as
/// `<configured>.<TEAM>`, or `<configured>.<TEAM>.<n>` (n = 2...6) when that
/// name is unavailable. They also add a per-bundle default group, so a
/// plain prefix match would be ambiguous. The bundle's
/// `embedded.mobileprovision` lists the groups actually granted, and both
/// app and extension resolve to the same shared name from it.
public enum AppGroupResolver {
    static let sideloadSuffixes = [""] + (2 ... 6).map { ".\($0)" }

    public static func resolve(
        configured: String?,
        entitledGroups: [String]?,
        teamID: String?,
    ) -> String? {
        guard let configured, !configured.isEmpty else { return nil }
        guard let entitledGroups, !entitledGroups.contains(configured) else {
            return configured
        }
        if let teamID, !teamID.isEmpty {
            for suffix in sideloadSuffixes {
                let candidate = "\(configured).\(teamID)\(suffix)"
                if entitledGroups.contains(candidate) {
                    return candidate
                }
            }
        }
        return configured
    }

    public static func resolve(bundle: Bundle) -> String? {
        let configured = bundle.object(forInfoDictionaryKey: "CALCOAppGroup") as? String
        let profile = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap(ProvisioningEntitlements.init(profileData:))
        return resolve(
            configured: configured,
            entitledGroups: profile?.applicationGroups,
            teamID: profile?.teamID,
        )
    }
}

/// The App Group and team entitlements of a provisioning profile.
struct ProvisioningEntitlements: Equatable {
    let applicationGroups: [String]
    let teamID: String?

    init(applicationGroups: [String], teamID: String?) {
        self.applicationGroups = applicationGroups
        self.teamID = teamID
    }

    /// Parses the XML plist embedded in a CMS-signed `.mobileprovision`.
    init?(profileData: Data) {
        guard let start = profileData.range(of: Data("<?xml".utf8)),
              let end = profileData.range(
                  of: Data("</plist>".utf8),
                  in: start.lowerBound ..< profileData.endIndex,
              ),
              let plist = try? PropertyListSerialization.propertyList(
                  from: profileData[start.lowerBound ..< end.upperBound],
                  format: nil,
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any]
        else { return nil }
        applicationGroups =
            entitlements["com.apple.security.application-groups"] as? [String] ?? []
        teamID = entitlements["com.apple.developer.team-identifier"] as? String
            ?? (plist["TeamIdentifier"] as? [String])?.first
    }
}
