import MNGKit
import SwiftUI
import UIKit

/// The "Gửi log lỗi" sheet.
///
/// It shows what will be sent, then uploads one report to the signed-in
/// owner's account. The report is built on the device; the only network call
/// is the authenticated `POST /api/v1/diagnostics`.
@MainActor
struct DiagnosticsView: View {
    let model: ShellModel

    @Environment(\.dismiss) private var dismiss

    @State private var phase: Phase = .idle
    @State private var snapshot = DiagnosticsSnapshot(
        logBytes: 0,
        systemReports: 0,
        systemReportBytes: 0
    )
    @State private var reportID: String?
    @State private var errorText: String?
    @State private var copied = false
    @State private var isLoading = true

    private enum Phase: Equatable {
        case idle
        case sending
        case sent
        case failed
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    summaryCard
                    privacyNote
                    if phase == .sent, let reportID {
                        successCard(reportID)
                    }
                    if let errorText {
                        errorCard(errorText)
                    }
                    actions
                }
                .padding(20)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Palette.bg.ignoresSafeArea())
            .navigationTitle(Strings.diagnosticsTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(Strings.close) { dismiss() }
                        .foregroundStyle(Palette.text2)
                }
            }
            .task { await loadSnapshot() }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "ladybug.fill")
                .font(Font.mng(22, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .background(
                    Palette.accent,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 5) {
                Text(Strings.diagnosticsTitle)
                    .font(Font.mng(19, weight: .bold))
                    .foregroundStyle(Palette.text)
                Text(Strings.diagnosticsIntro)
                    .font(Font.mng(13))
                    .foregroundStyle(Palette.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Summary

    private var summaryCard: some View {
        VStack(spacing: 0) {
            summaryRow(
                icon: "iphone",
                title: Strings.diagnosticsDevice,
                value: deviceText
            )
            divider
            summaryRow(
                icon: "app.badge",
                title: Strings.diagnosticsVersion,
                value: versionText
            )
            divider
            summaryRow(
                icon: "doc.text",
                title: Strings.diagnosticsLog,
                value: Strings.diagnosticsLogSize(snapshot.logBytes)
            )
            divider
            summaryRow(
                icon: "waveform.path.ecg",
                title: Strings.diagnosticsSystemReports,
                value: reportsText
            )
        }
        .padding(.horizontal, 14)
        .background(
            Palette.bgElevated,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Palette.hairline, lineWidth: 0.5)
        }
    }

    private func summaryRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(Font.mng(14, weight: .semibold))
                .foregroundStyle(Palette.accent)
                .frame(width: 24)

            Text(title)
                .font(Font.mng(14, weight: .medium))
                .foregroundStyle(Palette.text)

            Spacer(minLength: 12)

            Text(value)
                .font(Font.mng(13))
                .foregroundStyle(Palette.text3)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .frame(minHeight: 48)
    }

    private var deviceText: String {
        "\(UIDevice.current.model) · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }

    private var versionText: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(model.appVersion) (\(build))"
    }

    private var reportsText: String {
        guard snapshot.systemReports > 0 else {
            return Strings.diagnosticsNoReports
        }
        let size = MNGFormat.bytes(snapshot.systemReportBytes)
        return "\(Strings.diagnosticsReports(snapshot.systemReports)) · \(size)"
    }

    private var privacyNote: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield")
                .font(Font.mng(14, weight: .semibold))
                .foregroundStyle(Palette.green)
                .frame(width: 22)

            Text(Strings.diagnosticsPrivacy)
                .font(Font.mng(12))
                .foregroundStyle(Palette.text3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Palette.bgElevated,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    // MARK: - Result

    private func successCard(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(Strings.diagnosticsSent, systemImage: "checkmark.seal.fill")
                .font(Font.mng(14, weight: .semibold))
                .foregroundStyle(Palette.green)
            Text(Strings.diagnosticsSentBody)
                .font(Font.mng(12))
                .foregroundStyle(Palette.text3)
            Text(id)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Palette.text2)
                .textSelection(.enabled)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Palette.green.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(Strings.diagnosticsFailed, systemImage: "exclamationmark.triangle.fill")
                .font(Font.mng(14, weight: .semibold))
                .foregroundStyle(Palette.danger)
            Text(message)
                .font(Font.mng(12))
                .foregroundStyle(Palette.text3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Palette.dangerSoft,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    // MARK: - Actions

    private var actions: some View {
        VStack(spacing: 10) {
            Button {
                Task { await send() }
            } label: {
                HStack(spacing: 8) {
                    if phase == .sending {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: "paperplane.fill")
                            .font(Font.mng(13, weight: .semibold))
                    }
                    Text(
                        phase == .sending
                            ? Strings.diagnosticsSending
                            : Strings.diagnosticsSend
                    )
                    .font(Font.mng(15, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(
                    Palette.accent,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(phase == .sending || isLoading)

            Button {
                Task { await copyLog() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(Font.mng(12, weight: .semibold))
                    Text(copied ? Strings.diagnosticsCopied : Strings.diagnosticsCopy)
                        .font(Font.mng(13, weight: .medium))
                }
                .foregroundStyle(Palette.text2)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(
                    Palette.bgElevated2,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Actions

    private func loadSnapshot() async {
        snapshot = await Diagnostics.shared.snapshot()
        isLoading = false
    }

    private func copyLog() async {
        let log = await Diagnostics.shared.copyableLog()
        UIPasteboard.general.string = log.isEmpty ? Strings.diagnosticsLogEmpty : log
        copied = true
    }

    private func send() async {
        guard phase != .sending else { return }
        phase = .sending
        errorText = nil
        reportID = nil

        let context = makeContext()
        guard let report = await Diagnostics.shared.makeReport(context: context) else {
            errorText = Strings.diagnosticsFailed
            phase = .failed
            return
        }

        do {
            let response = try await model.client.sendDiagnostics(report.data)
            Diagnostics.shared.markSent(report)
            reportID = response.id
            phase = .sent
            snapshot = await Diagnostics.shared.snapshot()
        } catch let error as APIError {
            errorText = error.message
            phase = .failed
        } catch {
            errorText = error.localizedDescription
            phase = .failed
        }
    }

    private func makeContext() -> DiagnosticsContext {
        let library = model.library
        let backup = PhotoBackupEngine.shared
        return DiagnosticsContext(
            screen: Diagnostics.shared.currentScreen,
            tab: model.tab.rawValue,
            server: model.server.origin,
            username: model.store.session?.me.username ?? "",
            library: DiagnosticsContext.Library(
                items: library.page.items.count,
                total: Int(library.page.total),
                state: libraryStateText(library.loadState),
                layout: library.filters.layout.rawValue,
                kind: library.filters.kind.rawValue,
                year: library.filters.year,
                month: library.filters.month,
                selection: library.selectionMode,
                album: library.activeAlbum?.key
            ),
            backup: DiagnosticsContext.Backup(
                enabled: backup.isEnabled,
                status: backupStatusText(backup.status),
                pending: backup.pendingCount,
                uploaded: backup.uploaded,
                skipped: backup.skipped,
                failed: backup.failed,
                lastError: backup.lastError,
                lastRun: backup.lastRun.map { Self.iso8601($0) },
                wifiOnly: backup.wifiOnly,
                includeVideos: backup.includeVideos
            ),
            extras: [
                "app_version": model.appVersion,
                "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?",
                "server": model.server.origin,
            ]
        )
    }

    private func libraryStateText(_ state: LibraryModel.LoadState) -> String {
        switch state {
        case .idle: return "idle"
        case .loading: return "loading"
        case .ready: return "ready"
        case .failed(let message): return "failed: \(message)"
        }
    }

    private func backupStatusText(_ status: PhotoBackupEngine.Status) -> String {
        switch status {
        case .off: return "off"
        case .waitingForPermission: return "waiting_permission"
        case .idle: return "idle"
        case .scanning: return "scanning"
        case .uploading(let done, let total): return "uploading \(done)/\(total)"
        case .failed(let message): return "failed: \(message)"
        }
    }

    private static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private var divider: some View {
        Rectangle()
            .fill(Palette.hairline)
            .frame(height: 0.5)
    }
}
