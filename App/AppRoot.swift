import MNGKit
import SwiftUI

/// Root of the application: the same `checking → login → ready` machine as the
/// PWA `App` component.
struct AppRootView: View {
    @State private var store = SessionStore()

    var body: some View {
        Group {
            switch store.phase {
            case .checking:
                BootScreen(
                    state: store.bootError.map(BootState.failed) ?? .loading
                ) {
                    Task { await store.retry() }
                }
            case .login:
                LoginView(store: store)
            case .ready:
                ShellView(store: store)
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
    }
}

#Preview {
    AppRootView()
}
