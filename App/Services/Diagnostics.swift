import Darwin
import Foundation
import UIKit

#if canImport(MetricKit)
import MetricKit
#endif

/// What the app was doing when a report is made.
///
/// The values come from the shell and the backup engine. They are sent with
/// the log so a hang can be tied to a screen and a backup state without
/// asking the person to remember what happened.
struct DiagnosticsContext: Codable, Sendable {
    struct Library: Codable, Sendable {
        var items: Int
        var total: Int
        var state: String
        var layout: String
        var kind: String
        var year: Int?
        var month: Int?
        var selection: Bool
        var album: String?
    }

    struct Backup: Codable, Sendable {
        var enabled: Bool
        var status: String
        var pending: Int
        var uploaded: Int
        var skipped: Int
        var failed: Int
        var lastError: String?
        var lastRun: String?
        var wifiOnly: Bool
        var includeVideos: Bool
    }

    var screen: String
    var tab: String
    var server: String
    var username: String
    var library: Library
    var backup: Backup
    var extras: [String: String]
}

/// One report that is ready to upload.
struct DiagnosticsReport {
    let id: String
    let data: Data
    let logText: String
    let metricKitFiles: [URL]
    let logTruncated: Bool
    let generatedAt: Date
}

/// A small on-device recorder for the "Gửi log lỗi" screen.
///
/// It keeps a rolling text log, notices when the main thread stops answering
/// (the freeze the person experiences), and stores the hang/crash payloads
/// MetricKit delivers after the fact. Nothing leaves the device until the
/// person taps the send button; the report is uploaded to the owner's account
/// on the configured server.
final class Diagnostics: @unchecked Sendable {
    static let shared = Diagnostics()

    /// The text log is rotated at this size, so the app never keeps more than
    /// about twice this much in Application Support.
    private static let maxLogBytes: Int64 = 256 * 1024
    /// How much of the log a report carries.
    private static let reportLogBytes = 400 * 1024
    /// The hang/crash payloads are large. Keep the report under the server's
    /// 5 MiB body limit with room for the log, metadata and JSON syntax.
    private static let metricKitBudget = 2_500_000
    /// MetricKit diagnostics are delivered in batches. Keep a few batches so a
    /// report can include the one that matches the reported freeze.
    private static let maxMetricKitFiles = 20
    private static let maxMetricKitBytes: Int64 = 16 * 1024 * 1024

    private let queue = DispatchQueue(label: "com.mngcloud.diagnostics.log", qos: .utility)
    private let watchdogQueue = DispatchQueue(
        label: "com.mngcloud.diagnostics.watchdog",
        qos: .utility
    )
    private let lock = NSLock()
    private static let timestampLock = NSLock()
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private var started = false
    private var logHandle: FileHandle?
    private var logSize: Int64 = 0
    private var screen = "launch"
    private var active = false
    private var lastMainTick = CFAbsoluteTimeGetCurrent()
    private var hangStartedAt: CFAbsoluteTime?
    private var lastHangLog: CFAbsoluteTime = 0
    private var lastMemoryLog: CFAbsoluteTime = 0
    private var watchdog: DispatchSourceTimer?
    private var metricKitCollector: AnyObject?

    private init() {}

    // MARK: - Lifecycle

    /// Start the recorder. Safe to call more than once; only the first call
    /// installs the observers and the watchdog.
    @MainActor
    func start() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        Self.ensureDirectories()
        // Read what the previous process left before this one overwrites it.
        // An app that was killed while it was active did not go to the
        // background first; that is the difference between a crash and the
        // system suspending it.
        Self.recordPreviousSession()
        // A background wake is not an app the person is looking at. Recording
        // it as "active" would make the next launch report a crash after every
        // background upload.
        let launchedInBackground =
            UIApplication.shared.applicationState == .background
        Self.writeSessionState(launchedInBackground ? "background" : "active")
        // Battery monitoring is off by default. The report uses the level, and
        // the system only fills it in when monitoring is enabled.
        UIDevice.current.isBatteryMonitoringEnabled = true
        record(
            "app launch version=\(Self.appVersion) build=\(Self.appBuild) "
                + "device=\(Self.launchDeviceSummary()) "
                + "launch=\(launchedInBackground ? "background" : "foreground")"
        )
        let disk = Self.diskSpace()
        record(
            "launch state disk_free=\(disk.free) disk_total=\(disk.total) "
                + "thermal=\(Self.thermalStateName) "
                + "low_power=\(ProcessInfo.processInfo.isLowPowerModeEnabled) "
                + "\(Self.memorySummary())"
        )
        installObservers()
        startWatchdog()
        startMetricKit()
    }

    /// The screen that is currently visible, for a hang report.
    var currentScreen: String {
        lock.lock()
        defer { lock.unlock() }
        return screen
    }

    func setScreen(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        if screen == trimmed {
            lock.unlock()
            return
        }
        screen = trimmed
        lock.unlock()
        record("screen \(trimmed)")
    }

    /// Append one line to the rolling log.
    func record(_ message: String) {
        let thread = Thread.isMainThread ? "main" : "bg"
        let line = "\(Self.timestamp()) [\(thread)] [\(currentScreen)] \(message)\n"
        queue.async { [weak self] in
            self?.appendLine(line)
        }
    }

    // MARK: - Observers and watchdog

    private func installObservers() {
        let center = NotificationCenter.default
        center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.setActive(true)
        }
        center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.setActive(false)
        }
        center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.record("memory warning \(Self.memorySummary())")
        }
        center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.record("thermal state \(Self.thermalStateName)")
        }
        center.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.record("low power mode \(ProcessInfo.processInfo.isLowPowerModeEnabled)")
        }
    }

    private func setActive(_ value: Bool) {
        lock.lock()
        if active == value {
            lock.unlock()
            return
        }
        active = value
        lastMainTick = CFAbsoluteTimeGetCurrent()
        hangStartedAt = nil
        lastHangLog = 0
        lock.unlock()
        Self.writeSessionState(value ? "active" : "background")
        record(value ? "app active" : "app background")
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(
            deadline: .now() + 1,
            repeating: 1,
            leeway: .milliseconds(150)
        )
        timer.setEventHandler { [weak self] in
            self?.watchdogTick()
        }
        timer.resume()
        watchdog = timer
    }

    /// Notice a main thread that stopped servicing the run loop.
    ///
    /// A one-second timer lives on a background queue. Every tick also queues
    /// a main-thread block; if that block has not run for two seconds, the
    /// main thread is stuck. The first stall and every five seconds after it
    /// are written to the log, and the recovery time is recorded as well.
    private func watchdogTick() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let isActive = active
        let stalledFor = now - lastMainTick
        let alreadyStalled = hangStartedAt != nil
        lock.unlock()

        guard isActive else { return }
        // One memory line a minute makes a slow leak visible in the report
        // without filling the log. A freeze caused by memory pressure then
        // has a history, not just the number at the moment of the stall.
        lock.lock()
        let shouldLogMemory = now - lastMemoryLog >= 60
        if shouldLogMemory { lastMemoryLog = now }
        lock.unlock()
        if shouldLogMemory {
            // A heartbeat every minute: the next launch can tell how long
            // before the kill the process was still alive.
            Self.writeSessionState(active ? "active" : "background")
            record("memory \(Self.memorySummary())")
        }
        if stalledFor > 2 {
            if !alreadyStalled {
                lock.lock()
                // `lastMainTick` is the last moment the main thread was
                // known to answer, so the recovery line reports the real
                // length of the stall instead of the time since detection.
                hangStartedAt = lastMainTick
                lastHangLog = now
                lock.unlock()
                record(
                    "main thread stalled >2s \(Self.memorySummary())"
                )
            } else {
                lock.lock()
                let shouldLog = now - lastHangLog >= 5
                if shouldLog { lastHangLog = now }
                lock.unlock()
                if shouldLog {
                    record(
                        "main thread still stalled \(Int(stalledFor))s "
                            + "\(Self.memorySummary())"
                    )
                }
            }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let startedAt = self.hangStartedAt
            self.hangStartedAt = nil
            self.lastHangLog = 0
            self.lastMainTick = CFAbsoluteTimeGetCurrent()
            self.lock.unlock()
            if let startedAt {
                let milliseconds = Int(
                    (CFAbsoluteTimeGetCurrent() - startedAt) * 1000
                )
                self.record("main thread recovered after \(milliseconds)ms")
            }
        }
    }

    // MARK: - MetricKit

    private func startMetricKit() {
        #if canImport(MetricKit)
        guard metricKitCollector == nil else { return }
        let collector = MetricKitCollector()
        metricKitCollector = collector
        MXMetricManager.shared.add(collector)
        #endif
    }

    /// Store the payloads MetricKit delivered. It calls this while the app is
    /// running or after a crash/hang was collected by the system.
    func storeMetricKit(_ payloads: [Data]) {
        guard !payloads.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            Self.ensureDirectories()
            let stamp = Self.fileStamp()
            for (index, data) in payloads.enumerated() {
                let url = Self.metricKitDirectory
                    .appendingPathComponent("\(stamp)-\(index).json")
                try? data.write(to: url, options: .atomic)
            }
            Self.pruneMetricKit()
            self.appendLine(
                "\(Self.timestamp()) [bg] [\(self.currentScreen)] "
                    + "metrickit received=\(payloads.count) "
                    + "bytes=\(payloads.reduce(0) { $0 + $1.count })\n"
            )
        }
    }

    // MARK: - Report

    /// Build the JSON that is uploaded. Device properties are read on the main
    /// thread, the files on a utility thread.
    func makeReport(context: DiagnosticsContext) async -> DiagnosticsReport? {
        let device = await MainActor.run { Self.collectDeviceInfo() }
        let app = Self.collectAppInfo()
        return await Task.detached(priority: .utility) {
            Self.buildReport(context: context, device: device, app: app)
        }.value
    }

    /// The current log, for the "copy" fallback when the server is unreachable.
    func copyableLog() async -> String {
        await Task.detached(priority: .utility) {
            Self.readLogTail(maxBytes: Self.reportLogBytes).text
        }.value
    }

    /// Small numbers shown before the person taps send.
    func snapshot() async -> DiagnosticsSnapshot {
        await Task.detached(priority: .utility) {
            let log = Self.readLogTail(maxBytes: Self.reportLogBytes)
            let files = Self.metricKitFiles()
            return DiagnosticsSnapshot(
                logBytes: log.bytes,
                systemReports: files.count,
                systemReportBytes: files.reduce(Int64(0)) {
                    $0 + Self.fileSize(of: $1)
                }
            )
        }.value
    }

    /// The upload succeeded: the payloads it carried do not need to be sent
    /// again, and the report code is recorded in the log.
    func markSent(_ report: DiagnosticsReport) {
        queue.async { [weak self] in
            for url in report.metricKitFiles {
                try? FileManager.default.removeItem(at: url)
            }
            self?.appendLine(
                "\(Self.timestamp()) [bg] [\(report.id)] diagnostics sent "
                    + "bytes=\(report.data.count) "
                    + "metrickit=\(report.metricKitFiles.count)\n"
            )
        }
    }

    private static func buildReport(
        context: DiagnosticsContext,
        device: DeviceInfo,
        app: AppInfo
    ) -> DiagnosticsReport? {
        let id = UUID().uuidString
        let generatedAt = Date()
        let log = readLogTail(maxBytes: reportLogBytes)
        var metricKit: [[String: Any]] = []
        var includedFiles: [URL] = []
        var omitted = 0
        var remaining = metricKitBudget
        for url in metricKitFiles() {
            let size = Int(fileSize(of: url))
            guard size > 0, size <= remaining else {
                omitted += 1
                continue
            }
            guard let data = try? Data(contentsOf: url),
                  let value = try? JSONSerialization.jsonObject(with: data)
            else {
                omitted += 1
                continue
            }
            metricKit.append([
                "file": url.lastPathComponent,
                "payload": value,
            ])
            includedFiles.append(url)
            remaining -= size
        }

        var root: [String: Any] = [
            "schema": 1,
            "kind": "mngcloud.ios.diagnostics",
            "report_id": id,
            "generated_at": iso8601(generatedAt),
            "app": app.dictionary,
            "device": device.dictionary,
            "log": log.text,
            "log_truncated": log.truncated,
            "log_bytes": log.bytes,
            "metrickit": metricKit,
            "metrickit_omitted": omitted,
            "hang_events": log.text
                .split(separator: "\n")
                .filter { $0.contains("main thread stalled") }
                .count,
        ]
        if let encoded = try? JSONEncoder().encode(context),
           let object = try? JSONSerialization.jsonObject(with: encoded) {
            root["context"] = object
        }

        guard JSONSerialization.isValidJSONObject(root),
              let data = try? JSONSerialization.data(
                withJSONObject: root,
                options: [.withoutEscapingSlashes]
              )
        else {
            return nil
        }
        return DiagnosticsReport(
            id: id,
            data: data,
            logText: log.text,
            metricKitFiles: includedFiles,
            logTruncated: log.truncated,
            generatedAt: generatedAt
        )
    }

    // MARK: - Device and app information

    private struct AppInfo {
        let version: String
        let build: String
        let bundle: String
        let configuration: String

        var dictionary: [String: Any] {
            [
                "version": version,
                "build": build,
                "bundle": bundle,
                "configuration": configuration,
            ]
        }
    }

    private struct DeviceInfo {
        let model: String
        let hardware: String
        let system: String
        let locale: String
        let timezone: String
        let lowPowerMode: Bool
        let thermalState: String
        let batteryLevel: Int?
        let batteryState: String
        let memoryFootprint: UInt64
        let physicalMemory: UInt64
        let diskFree: Int64
        let diskTotal: Int64
        let uptime: TimeInterval
        let processorCount: Int

        var dictionary: [String: Any] {
            var values: [String: Any] = [
                "model": model,
                "hardware": hardware,
                "system": system,
                "locale": locale,
                "timezone": timezone,
                "low_power_mode": lowPowerMode,
                "thermal_state": thermalState,
                "battery_state": batteryState,
                "memory_footprint": memoryFootprint,
                "physical_memory": physicalMemory,
                "disk_free": diskFree,
                "disk_total": diskTotal,
                "uptime": uptime,
                "processor_count": processorCount,
            ]
            if let batteryLevel {
                values["battery_level"] = batteryLevel
            }
            return values
        }
    }

    @MainActor
    private static func collectDeviceInfo() -> DeviceInfo {
        let device = UIDevice.current
        let process = ProcessInfo.processInfo
        let disk = diskSpace()
        let level = device.batteryLevel
        return DeviceInfo(
            model: device.model,
            hardware: hardwareModel(),
            system: "\(device.systemName) \(device.systemVersion)",
            locale: Locale.current.identifier,
            timezone: TimeZone.current.identifier,
            lowPowerMode: process.isLowPowerModeEnabled,
            thermalState: thermalStateName,
            batteryLevel: level >= 0 ? Int((level * 100).rounded()) : nil,
            batteryState: batteryStateName,
            memoryFootprint: residentMemory(),
            physicalMemory: process.physicalMemory,
            diskFree: disk.free,
            diskTotal: disk.total,
            uptime: process.systemUptime,
            processorCount: process.processorCount
        )
    }

    private static func collectAppInfo() -> AppInfo {
        let bundle = Bundle.main
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let identifier = bundle.bundleIdentifier ?? "com.mngcloud.app"
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        return AppInfo(
            version: version,
            build: build,
            bundle: identifier,
            configuration: configuration
        )
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    private static var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    @MainActor
    private static func launchDeviceSummary() -> String {
        "\(UIDevice.current.model) \(UIDevice.current.systemName) "
            + "\(UIDevice.current.systemVersion) \(hardwareModel())"
    }

    private static var thermalStateName: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    @MainActor
    private static var batteryStateName: String {
        switch UIDevice.current.batteryState {
        case .unknown: return "unknown"
        case .unplugged: return "unplugged"
        case .charging: return "charging"
        case .full: return "full"
        @unknown default: return "unknown"
        }
    }

    private static func hardwareModel() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        return mirror.children.reduce(into: "") { result, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            result.append(String(UnicodeScalar(UInt8(value))))
        }
    }

    /// Resident memory of this process. A freeze caused by memory pressure is
    /// easier to see when the report carries the number at the moment of the
    /// stall.
    private static func residentMemory() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(
                to: integer_t.self,
                capacity: Int(count)
            ) { rebound in
                task_info(
                    mach_task_self_,
                    task_flavor_t(MACH_TASK_BASIC_INFO),
                    rebound,
                    &count
                )
            }
        }
        return result == KERN_SUCCESS ? info.resident_size : 0
    }

    /// The number iOS uses when it decides that the app is too large.
    ///
    /// `resident_size` only counts pages that are currently in RAM, so a
    /// process can look small while its footprint (compressed pages, I/O
    /// buffers, GPU memory) is what triggers the memory warnings. The
    /// jetsam limit is enforced on `phys_footprint`.
    static func memoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(
                to: integer_t.self,
                capacity: Int(count)
            ) { rebound in
                task_info(
                    mach_task_self_,
                    task_flavor_t(TASK_VM_INFO),
                    rebound,
                    &count
                )
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// Footprint in megabytes, for the backup log.
    static func memoryFootprintMB() -> Int {
        Int(memoryFootprint() / 1_048_576)
    }

    private static func memorySummary() -> String {
        "footprint=\(memoryFootprint()) resident=\(residentMemory())"
    }

    // MARK: - Previous session

    private static var sessionStateURL: URL {
        baseDirectory.appendingPathComponent("session.state")
    }

    /// Remember whether the process is in the foreground.
    ///
    /// The file is read at the next launch: a process that died while it was
    /// still "active" did not go through `didEnterBackground`, which points
    /// at a crash or at the system killing it instead of a normal exit.
    private static func writeSessionState(_ state: String) {
        let line = "\(state) \(Date().timeIntervalSince1970)\n"
        try? Data(line.utf8).write(to: sessionStateURL, options: .atomic)
    }

    private static func recordPreviousSession() {
        guard let data = try? Data(contentsOf: sessionStateURL),
              let text = String(data: data, encoding: .utf8)
        else { return }
        let parts = text.split(separator: " ")
        guard parts.count >= 2, let stamp = Double(parts[1]) else { return }
        let age = Int(Date().timeIntervalSince1970 - stamp)
        Diagnostics.shared.record(
            "previous session state=\(parts[0]) age=\(age)s"
        )
    }

    private static func diskSpace() -> (free: Int64, total: Int64) {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey,
        ])
        return (
            values?.volumeAvailableCapacityForImportantUsage ?? 0,
            Int64(values?.volumeTotalCapacity ?? 0)
        )
    }

    private static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    // MARK: - Files

    private static var baseDirectory: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mng-diagnostics", isDirectory: true)
    }

    private static var logURL: URL {
        baseDirectory.appendingPathComponent("app.log")
    }

    private static var rotatedLogURL: URL {
        baseDirectory.appendingPathComponent("app.log.1")
    }

    private static var metricKitDirectory: URL {
        baseDirectory.appendingPathComponent("metrickit", isDirectory: true)
    }

    private static func ensureDirectories() {
        let manager = FileManager.default
        for directory in [baseDirectory, metricKitDirectory] {
            try? manager.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var base = baseDirectory
        try? base.setResourceValues(values)
    }

    private static func timestamp() -> String {
        timestampLock.lock()
        defer { timestampLock.unlock() }
        return timestampFormatter.string(from: Date())
    }

    private static func fileStamp() -> String {
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        return "\(millis)-\(UUID().uuidString.prefix(8))"
    }

    private static func fileSize(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private static func metricKitFiles() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: metricKitDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        )) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { lhs, rhs in
                let left = (try? lhs.resourceValues(
                    forKeys: [.contentModificationDateKey]
                ).contentModificationDate) ?? .distantPast
                let right = (try? rhs.resourceValues(
                    forKeys: [.contentModificationDateKey]
                ).contentModificationDate) ?? .distantPast
                return left > right
            }
    }

    private static func pruneMetricKit() {
        let files = metricKitFiles().reversed()
        var total = files.reduce(Int64(0)) { $0 + fileSize(of: $1) }
        var count = files.count
        for url in files {
            guard count > maxMetricKitFiles || total > maxMetricKitBytes else {
                break
            }
            total -= fileSize(of: url)
            count -= 1
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func readLogTail(
        maxBytes: Int
    ) -> (text: String, bytes: Int, truncated: Bool) {
        var data = Data()
        for url in [rotatedLogURL, logURL] {
            if let chunk = try? Data(contentsOf: url) {
                data.append(chunk)
            }
        }
        let total = data.count
        let truncated = total > maxBytes
        if truncated {
            data = Data(data.suffix(maxBytes))
        }
        return (
            String(decoding: data, as: UTF8.self),
            total,
            truncated
        )
    }

    // MARK: - Log file

    private func appendLine(_ line: String) {
        Self.ensureDirectories()
        if logHandle == nil {
            openLog()
        }
        guard let handle = logHandle else { return }
        let data = Data(line.utf8)
        do {
            try handle.write(contentsOf: data)
            logSize += Int64(data.count)
        } catch {
            closeLog()
            return
        }
        if logSize >= Self.maxLogBytes {
            rotateLog()
        }
    }

    private func openLog() {
        let manager = FileManager.default
        if !manager.fileExists(atPath: Self.logURL.path) {
            manager.createFile(atPath: Self.logURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: Self.logURL) else {
            return
        }
        handle.seekToEndOfFile()
        logHandle = handle
        let attributes = try? manager.attributesOfItem(atPath: Self.logURL.path)
        logSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func closeLog() {
        try? logHandle?.close()
        logHandle = nil
        logSize = 0
    }

    private func rotateLog() {
        closeLog()
        let manager = FileManager.default
        try? manager.removeItem(at: Self.rotatedLogURL)
        try? manager.moveItem(at: Self.logURL, to: Self.rotatedLogURL)
        openLog()
    }
}

/// The numbers shown on the diagnostics screen before sending.
struct DiagnosticsSnapshot: Sendable {
    let logBytes: Int
    let systemReports: Int
    let systemReportBytes: Int64
}

#if canImport(MetricKit)
private final class MetricKitCollector: NSObject, MXMetricManagerSubscriber {
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        Diagnostics.shared.storeMetricKit(payloads.map { $0.jsonRepresentation() })
    }
}
#endif
