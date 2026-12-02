import SwiftUI
import UIKit

@main
struct MNGCloudApp: App {
    /// The delegate registers the background tasks before the app finishes
    /// launching, which iOS requires.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            RootGate()
        }
    }
}

/// Keeps the heavy SwiftUI hierarchy out of a background launch.
///
/// iOS wakes the app in the background to deliver a URLSession event and
/// requires the scene to update within ten seconds. Building the whole shell
/// there spent that budget inside AttributeGraph and the app was killed with
/// `0x8BADF00D` (scene-update watchdog). The upload session is handled by the
/// app delegate, so a background launch only needs an empty scene.
///
/// The real view is type-erased: `AppRootView` contains the whole library,
/// viewer and editor hierarchy, and AttributeGraph used to compute a layout
/// descriptor for all of it while the app was still in the background.
private struct RootGate: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsUI = false

    private var inBackground: Bool {
        // `scenePhase` alone is not enough at launch: SwiftUI can evaluate the
        // body once with `.inactive` before the scene settles into
        // `.background`. The application state is the authoritative answer
        // for a process that iOS started to deliver a URLSession event.
        scenePhase == .background
            || UIApplication.shared.applicationState == .background
    }

    var body: some View {
        Group {
            if showsUI || !inBackground {
                AnyView(AppRootView())
            } else {
                AnyView(Color.clear)
            }
        }
        .onAppear {
            if !inBackground {
                showsUI = true
            } else {
                Diagnostics.shared.record("background launch: UI skipped")
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .background {
                showsUI = true
            }
        }
    }
}
