import MNGKit
import SwiftUI

/// Root of the application: the same `checking → login → ready` machine as the
/// PWA `App` component.
struct AppRootView: View {
    @State private var store = SessionStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch store.phase {
            case .checking:
                AnyView(
                    BootScreen(
                        state: store.bootError.map(BootState.failed) ?? .loading
                    ) {
                        Task { await store.retry() }
                    }
                )
            case .login:
                // The branches are type-erased: the root view is built while
                // the app is still launching, and a giant conditional type
                // made AttributeGraph spend seconds computing its layout
                // descriptor on a background wake.
                AnyView(LoginView(store: store))
            case .ready:
                AnyView(ShellView(store: store))
            }
        }
        .task {
            Diagnostics.shared.record("session start")
            await store.start()
            Diagnostics.shared.record("session start finished phase=\(store.phase)")
        }
        .onChange(of: store.phase) { _, phase in
            Diagnostics.shared.record("session phase \(phase)")
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await store.refreshIfNeeded() }
        }
    }
}

#Preview {
    AppRootView()
}
