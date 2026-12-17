import ArchiveCore

/// Where Pro comes from. The open app has no purchase code: it is free, unless a Debug build
/// is told otherwise (see `DebugEntitlements`). The App Store build leaves this file out and
/// gives its own function of the same name.
@MainActor func makeEntitlements() -> any Entitlements {
    DebugEntitlements.current
}
