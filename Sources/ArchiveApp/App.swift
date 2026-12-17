import AppKit
import ArchiveCore
import SwiftUI

@main
struct DewPointApp: App {
    @State private var model = AppModel(entitlements: startingEntitlements())

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model)
        } label: {
            MenuBarLabel(state: model.overallState)
        }
        .menuBarExtraStyle(.window)

        Window("Set Up DewPoint", id: "setup") {
            SetupView(model: model)
        }
        .windowResizability(.contentSize)
        // Opens by itself on the first launch only.
        .defaultLaunchBehavior(model.settings.setupDone ? .suppressed : .presented)

        Window("DewPoint Settings", id: "settings") {
            SettingsView(model: model)
        }
        .windowResizability(.contentSize)

        Window("Problems", id: "problems") {
            ProblemsView(model: model)
        }
        .defaultSize(width: 560, height: 420)
    }
}

struct MenuBarLabel: View {
    let state: OverallState

    var body: some View {
        Image(systemName: symbol)
            .accessibilityLabel(label)
    }

    private var symbol: String {
        switch state {
        case .notSetUp: return "drop"
        case .caughtUp: return "checkmark.circle"
        case .copying: return "arrow.triangle.2.circlepath"
        case .waiting: return "clock"
        case .needsAttention: return "exclamationmark.triangle"
        }
    }

    private var label: String {
        switch state {
        case .notSetUp: return "DewPoint: not set up"
        case .caughtUp: return "DewPoint: caught up"
        case .copying: return "DewPoint: copying"
        case .waiting: return "DewPoint: waiting"
        case .needsAttention: return "DewPoint: needs attention"
        }
    }
}

/// Pro as the build gives it, or in demo mode always Pro.
@MainActor func startingEntitlements() -> any Entitlements {
    #if DEBUG
    if DemoMode.isOn { return DemoEntitlements() }
    #endif
    return makeEntitlements()
}

/// Debug builds only: `defaults write app.gvdb.DewPoint debugPro -bool YES` unlocks Pro for testing.
/// Release builds always start free until the Pro purchase arrives.
@MainActor
enum DebugEntitlements {
    static var current: any Entitlements {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "debugPro") { return DebugPro() }
        #endif
        return FreeEntitlements()
    }
}

#if DEBUG
private struct DebugPro: Entitlements {
    var isPro: Bool { true }
}
#endif
