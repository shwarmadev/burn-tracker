// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Burn",
    platforms: [.macOS("15.6")],
    products: [
        .library(name: "BurnCore", targets: ["BurnCore"]),
        // Exported so another package can build its own burn-control entry on this core.
        .library(name: "BurnControl", targets: ["BurnControl"]),
        .library(name: "BurnAccounts", targets: ["BurnAccounts"]),
        // Exported too: the account folder (AccountFolder).
        .library(name: "BurnProfile", targets: ["BurnProfile"]),
        // Exported too: the bounded child-process waits.
        .library(name: "ProcessExit", targets: ["ProcessExit"]),
        .executable(name: "BurnApp", targets: ["BurnApp"]),
        .executable(name: "burn-control", targets: ["BurnControlCommand"]),
    ],
    targets: [
        // Every rule Burn decides by, pure: no clock, files or network.
        .target(name: "BurnLogic"),
        // The build profile's Swift values (Sources/BurnProfile/BuildProfile.swift).
        .target(name: "BurnProfile"),
        // Bounded waits on a child Process, never waitUntilExit() (a guard test enforces that).
        .target(name: "ProcessExit"),
        .target(name: "BurnCore", dependencies: ["BurnLogic"], linkerSettings: [.linkedLibrary("sqlite3")]),
        // What the app does apart from its views, so it can be tested.
        .target(name: "BurnAppSupport", dependencies: ["BurnCore", "BurnLogic", "ProcessExit", "BurnAccounts"], linkerSettings: [.linkedFramework("Carbon")]),
        .executableTarget(name: "BurnApp", dependencies: ["BurnCore", "BurnAppSupport", "BurnProfile"]),

        // Logins, provider calls, safe switches and credits.
        .target(
            name: "BurnAccounts",
            dependencies: ["BurnProfile", "ProcessExit", "BurnCore", "BurnLogic"],
            // Security: whether the Keychain is locked, and its error codes (MacClaudeScratchKeychain).
            linkerSettings: [.linkedFramework("Security")]
        ),
        // The service (BurnService), its commands, the request queue and status.json.
        .target(name: "BurnControl", dependencies: ["BurnAccounts", "BurnProfile", "ProcessExit", "BurnCore", "BurnLogic"]),
        // burn-control, the core with no ops (ControlComposition.public). burn-claude, the Claude helper, is the
        // same binary under that name.
        .executableTarget(name: "BurnControlCommand", dependencies: ["BurnControl"]),

        .testTarget(name: "BurnLogicTests", dependencies: ["BurnLogic"]),
        .testTarget(name: "ProcessExitTests", dependencies: ["ProcessExit"]),
        .testTarget(name: "BurnCoreTests", dependencies: ["BurnCore", "BurnProfile", "ProcessExit"]),
        .testTarget(name: "BurnAppSupportTests", dependencies: ["BurnAppSupport", "BurnCore", "BurnLogic", "BurnAccounts"]),
        .testTarget(name: "BurnControlTests", dependencies: ["BurnControl", "BurnAccounts", "BurnCore", "BurnProfile",
                                                             "BurnLogic"]),
        .testTarget(name: "BurnAccountsTests", dependencies: ["BurnAccounts", "ProcessExit", "BurnCore"]),
    ]
)
