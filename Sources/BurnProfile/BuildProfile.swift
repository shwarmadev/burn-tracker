// The build profile's Swift values. Plain builds use the record below, kept equal to
// profile/public.json by BuildProfileTests; scripted builds replace it through
// scripts/profile-swift.sh.
public enum BuildProfile {
    /// The unified log subsystem of the account service and its helper.
    public static let loggerSubsystem = field(1)
    /// The sha256 of the profile file these values came from, as a marker
    /// (scripts/check-burn-profile.sh). A plain build has none.
    public static let profileDigest = field(0)
    /// The app's bundle identifier, so setup knows its own builds by what was compiled in, never by a file it reads.
    public static let bundleIdentifier = field(2)

    /// Every value comes out of one string literal that starts with the marker, so any binary that
    /// reads a value also carries its profile's marker.
    private static func field(_ index: Int) -> String {
        String(record.split(separator: "\n", omittingEmptySubsequences: false)[index])
    }
}

#if !BURN_PROFILE_GENERATED
extension BuildProfile {
    /// "marker\nloggerSubsystem\nbundleIdentifier"
    static let record = "burn-profile-swift-sha256:none\ndev.burn\ndev.burn.app"
}
#endif
