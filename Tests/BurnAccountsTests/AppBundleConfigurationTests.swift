import BurnAccounts
import Foundation
import Testing

/// The app bundle's Info.plist and build profile.
@Suite("macOS app bundle configuration")
struct AppBundleConfigurationTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    @Test("allows HTTPS only and never asks for the local network")
    func networkPolicy() throws {
        let data = try Data(contentsOf: Self.root.appending(path: "App/Info.plist"))
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        #expect(plist["NSAppTransportSecurity"] == nil)
        #expect(!(plist["CFBundleIdentifier"] as? String ?? "").isEmpty)
        #expect(plist["NSLocalNetworkUsageDescription"] == nil)
    }

    @Test("Burn's User-Agent version is the bundle's version")
    func userAgentVersion() throws {
        let data = try Data(contentsOf: Self.root.appending(path: "App/Info.plist"))
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["CFBundleShortVersionString"] as? String == burnVersion)
    }

    @Test("the app names its icon and the build bundles it")
    func icon() throws {
        let data = try Data(contentsOf: Self.root.appending(path: "App/Info.plist"))
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let name = try #require(plist["CFBundleIconFile"] as? String)
        #expect(FileManager.default.fileExists(atPath: Self.root.appending(path: "App/\(name).icns").path))
        let build = try String(contentsOf: Self.root.appending(path: "scripts/build-app.sh"), encoding: .utf8)
        #expect(build.contains("${root}/App/\(name).icns"))
    }

    @Test("the public profile bundles the public Info.plist")
    func publicProfile() throws {
        let url = Self.root.appending(path: "profile/public.json")
        let profile = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        #expect(Set(profile.keys) == [
            "infoPlist", "bundleIdentifier", "controlIdentifier", "loggerSubsystem",
        ])
        let plist = url.deletingLastPathComponent().appending(path: try #require(profile["infoPlist"] as? String)).standardized
        #expect(plist == Self.root.appending(path: "App/Info.plist").standardized)
        #expect(!(profile["controlIdentifier"] as? String ?? "").isEmpty)
    }
}
