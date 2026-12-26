import SwiftUI

/// What this build has. `./build_app.sh --lite` compiles with NO_HOUDINI: the app for
/// other artists (Daniel, 2026-10-29), ShotGrid only, with every Houdini control hidden
/// (not greyed): runs, rounds, Open Scene, Set Shot, the connection and its status.
enum Build {
    #if NO_HOUDINI
    static let hasHoudini = false
    #else
    static let hasHoudini = true
    #endif
}

extension View {
    /// Draws nothing in the lite build. Houdini-only views put it on their own body, so
    /// wherever they're used they vanish there; use it directly for one-off controls.
    @ViewBuilder func houdiniOnly() -> some View {
        if Build.hasHoudini { self }
    }
}
