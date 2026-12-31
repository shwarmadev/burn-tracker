// What a `burn-control` entry point chooses: the ops. Each entry's main.swift passes one of these to
// `ControlCommand.main`, so tests can check what an entry selects without running the command. The public entry uses
// `.public`; a private package defines its own.

public struct ControlComposition {
    /// Builds the ops from the service's paths; only called for `run`.
    public let controlExtension: @MainActor (AppPaths) -> any ControlExtension

    public init(controlExtension: @escaping @MainActor (AppPaths) -> any ControlExtension) {
        self.controlExtension = controlExtension
    }

    /// Usage tracking and account switching only: no ops.
    public static var `public`: ControlComposition {
        ControlComposition(controlExtension: { _ in NoControlExtension() })
    }
}
