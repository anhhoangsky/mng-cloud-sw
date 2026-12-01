import MNGKit
import SwiftUI
import UIKit

/// A dark screen that keeps the app open while a backup finishes.
///
/// iOS does not suspend the app while it is in the foreground, so a backup
/// only needs the screen to stay on. This screen turns the brightness down to
/// the minimum, disables the idle timer and shows a single line of progress.
/// Touching anywhere closes it and restores the previous brightness.
@MainActor
struct BackupModeView: View {
    let engine: PhotoBackupEngine

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var previousBrightness: CGFloat?
    @State private var isDimmed = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: statusIcon)
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.white.opacity(0.55))

                Text(statusText)
                    .font(Font.mng(17, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .multilineTextAlignment(.center)

                Text(summary)
                    .font(Font.mng(13))
                    .foregroundStyle(.white.opacity(0.4))
                    .multilineTextAlignment(.center)

                Text(Strings.backupModeHint)
                    .font(Font.mng(12))
                    .foregroundStyle(.white.opacity(0.3))
                    .padding(.top, 12)
            }
            .padding(32)
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .contentShape(Rectangle())
        .onTapGesture {
            dismiss()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Strings.backupModeExit)
        .onAppear {
            Diagnostics.shared.record("backup screen on")
            applyDimming()
        }
        .onDisappear {
            Diagnostics.shared.record("backup screen off")
            restoreBrightness()
        }
        .onChange(of: scenePhase) { _, phase in
            // Leaving the app must restore the display: the next app the
            // person opens should not start at zero brightness.
            if phase == .active {
                applyDimming()
            } else {
                restoreBrightness()
            }
        }
    }

    // MARK: - Dimming

    private func applyDimming() {
        guard !isDimmed else { return }
        isDimmed = true
        UIApplication.shared.isIdleTimerDisabled = true
        let screen = UIScreen.main
        if previousBrightness == nil {
            previousBrightness = screen.brightness
        }
        // Keep a little light so the screen does not look broken and the
        // person can still find the tap target.
        screen.brightness = 0.02
    }

    private func restoreBrightness() {
        guard isDimmed else { return }
        isDimmed = false
        UIApplication.shared.isIdleTimerDisabled = false
        if let previousBrightness {
            UIScreen.main.brightness = previousBrightness
        }
    }

    // MARK: - Status

    private var statusText: String {
        switch engine.status {
        case .off:
            return Strings.backupStatusOff
        case .waitingForPermission:
            return Strings.backupStatusPermission
        case .idle:
            return engine.pendingCount > 0
                ? Strings.backupPending(engine.pendingCount)
                : Strings.backupModeDone
        case .scanning:
            return Strings.backupStatusScanning
        case .uploading(let done, let total):
            return Strings.backupProgress(done, total)
        case .failed(let message):
            return message
        }
    }

    private var summary: String {
        var parts = [
            Strings.backupSummary(
                uploaded: engine.uploaded,
                skipped: engine.skipped,
                failed: engine.failed
            )
        ]
        if engine.pendingCount > 0 {
            parts.append(Strings.backupPending(engine.pendingCount))
        }
        return parts.joined(separator: " · ")
    }

    private var statusIcon: String {
        switch engine.status {
        case .off: return "pause.circle"
        case .waitingForPermission: return "exclamationmark.triangle"
        case .idle: return "checkmark.circle"
        case .scanning: return "magnifyingglass"
        case .uploading: return "arrow.up.circle"
        case .failed: return "exclamationmark.triangle"
        }
    }
}
