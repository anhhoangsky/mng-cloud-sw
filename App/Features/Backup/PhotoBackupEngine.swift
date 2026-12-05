import AVFoundation
import Foundation
import ImageIO
import MNGKit
import Observation
import Photos
import UIKit

/// Automatic backup of the device photo library into the cloud library.
///
/// The engine keeps a durable queue of the assets that still have to reach the
/// server. The transfer itself runs in a background `URLSession`, so an upload
/// keeps going after the app is suspended and iOS relaunches the app to
/// deliver the result. A `BGProcessingTask` wakes the app when the device is
/// idle so new photos are picked up, and the queue survives a termination.
///
/// This is the part that is better than the Seafile client: Seafile relies on
/// the short background windows iOS grants a `BGTask`, so a large backlog is
/// constantly interrupted. Here the bytes travel in a session the system owns,
/// the queue is persistent, and only photos that are actually new are looked
/// at.
@MainActor
@Observable
final class PhotoBackupEngine {
    enum Status: Equatable {
        case off
        case waitingForPermission
        case idle
        case scanning
        case uploading(done: Int, total: Int)
        case failed(String)
    }

    /// One asset waiting to reach the library.
    struct Job: Codable, Identifiable, Equatable {
        let id: UUID
        /// The `PHAsset` local identifier, so the file can be staged again
        /// after the app was terminated.
        let localIdentifier: String
        let name: String
        let mime: String
        let creationDate: Date
        let isLivePhoto: Bool
        /// The background tasks that carry the upload, once they are running.
        /// A Live Photo is two files, so there can be more than one.
        var taskIDs: Set<Int>
        /// How many times the transfer failed.
        var attempts: Int
        /// The earliest moment the next attempt may start.
        var nextAttempt: Date?
        /// The multipart bodies of the transfers the system is running.
        ///
        /// The staging copies do not survive a relaunch, but a background
        /// transfer still reads its body after the app was relaunched. Saving
        /// these paths is what lets the next launch tell a live body apart
        /// from the leftover of a killed run.
        var scratch: [URL]?
    }

    /// How aggressively the backup may use the device.
    ///
    /// The limits used to be constants tuned for the oldest phone in use. A
    /// newer phone can stage more photos at once and keep a larger thumbnail
    /// cache without making the rest of the system struggle, so the person
    /// can pick a mode or let the app follow the installed RAM.
    enum Performance: String, Codable, CaseIterable, Identifiable {
        case auto
        case economy
        case balanced
        case performance

        var id: String { rawValue }

        var title: String {
            switch self {
            case .auto: return Strings.backupPerformanceAuto
            case .economy: return Strings.backupPerformanceEconomy
            case .balanced: return Strings.backupPerformanceBalanced
            case .performance: return Strings.backupPerformanceHigh
            }
        }

        var detail: String {
            switch self {
            case .auto: return Strings.backupPerformanceAutoBody
            case .economy: return Strings.backupPerformanceEconomyBody
            case .balanced: return Strings.backupPerformanceBalancedBody
            case .performance: return Strings.backupPerformanceHighBody
            }
        }
    }

    /// The limits one performance mode applies.
    private struct PerformanceProfile {
        let inFlight: Int
        let memoryCeilingMB: Int
        let thumbnailCount: Int
        let thumbnailCostMB: Int
    }

    /// What the user can change.
    struct Settings: Codable, Equatable {
        var isEnabled = false
        /// Only back up on Wi-Fi.
        var wifiOnly = true
        var includeVideos = true
        /// How many files are staged at once and how much memory the backup
        /// may use. `.auto` follows the amount of RAM in the device.
        var performance: Performance = .auto

        static let storageKey = "mng.backup.settings.v1"

        init() {}

        private enum CodingKeys: String, CodingKey {
            case isEnabled, wifiOnly, includeVideos, performance
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Every key is optional so an install that predates this setting
            // keeps its backup enabled instead of falling back to defaults.
            isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
            wifiOnly = try container.decodeIfPresent(Bool.self, forKey: .wifiOnly) ?? true
            includeVideos = try container.decodeIfPresent(Bool.self, forKey: .includeVideos) ?? true
            performance = (try? container.decodeIfPresent(Performance.self, forKey: .performance)) ?? .auto
        }
    }

    /// How many times a job is tried before it is given up on.
    private static let maximumAttempts = 5

    private static let lowProfile = PerformanceProfile(
        inFlight: 1,
        memoryCeilingMB: 300,
        thumbnailCount: 200,
        thumbnailCostMB: 32
    )
    private static let mediumProfile = PerformanceProfile(
        inFlight: 2,
        memoryCeilingMB: 450,
        thumbnailCount: 400,
        thumbnailCostMB: 64
    )
    private static let highProfile = PerformanceProfile(
        inFlight: 4,
        memoryCeilingMB: 700,
        thumbnailCount: 800,
        thumbnailCostMB: 128
    )

    /// The limits of the selected mode.
    ///
    /// `.auto` uses the amount of RAM: a phone advertised with 4 GB reports
    /// just under 4 GiB, so the medium profile starts at 3 GiB. A 6 GB or
    /// larger phone can afford the high one. The setting can still be changed
    /// by hand, because the rest of the system matters too.
    private var activeProfile: PerformanceProfile {
        switch settings.performance {
        case .economy: return Self.lowProfile
        case .balanced: return Self.mediumProfile
        case .performance: return Self.highProfile
        case .auto:
            let ram = ProcessInfo.processInfo.physicalMemory
            if ram >= 6 * 1024 * 1024 * 1024 { return Self.highProfile }
            if ram >= 3 * 1024 * 1024 * 1024 { return Self.mediumProfile }
            return Self.lowProfile
        }
    }

    static let shared = PhotoBackupEngine()

    // MARK: - State

    private(set) var status: Status = .off
    private(set) var uploaded = 0
    private(set) var skipped = 0
    private(set) var failed = 0
    /// The reason of the last failed upload.
    ///
    /// The status is back to idle after the next run, so the message is
    /// kept here as well: the photos that did not make it must stay
    /// visible until they are uploaded or given up on.
    private(set) var lastError: String?
    private(set) var lastRun: Date?
    /// The assets that still have to reach the library.
    private(set) var queue: [Job] = []
    /// The scan only looks at photos that are at least this old.
    private(set) var scannedUntil: Date?
    /// The assets that are already in the library, with their capture date.
    /// Only the ones near the scan boundary are kept, so the map stays small.
    private(set) var handled: [String: Date] = [:]

    private var settings = Settings()
    private var runTask: Task<Void, Never>?
    private var changeObserver: PhotoLibraryObserver?
    /// Whether the tasks the system still runs were compared with the queue.
    /// This only has to happen once per launch; doing it during a run can
    /// mistake a task that is being handed over for a dead one.
    private var reconciled = false
    /// One batch of staging is being handed to the session.
    private var isPumping = false
    /// The staged files of the running jobs, so they can be removed when the
    /// transfer is done. The multipart bodies also live in `Job.scratch`; the
    /// staging copies only live here, because a relaunch never reads them.
    private var stagedFiles: [UUID: [URL]] = [:]

    /// A memory warning pauses new staging: decoding a photo while the
    /// system is already short of memory is what turns a warning into a
    /// freeze.
    private var memoryPressureUntil: Date?
    /// A large copy is not started when the phone is almost out of space.
    /// Filling the data volume while three copies of a video exist is what
    /// turns a failed write into a frozen system.
    private var diskPressureUntil: Date?
    /// A retry scheduled for after the device cooled down or freed memory.
    private var resumeTask: Task<Void, Never>?
    private var pressureObservers: [NSObjectProtocol] = []

    /// The client is owned by the shell; without a session there is nothing to
    /// upload to.
    var client: MNGAPIClient?

    private init() {
        settings = Self.loadSettings()
        let state = Self.loadState()
        queue = state.jobs
        scannedUntil = state.scannedUntil
        handled = state.handled
        uploaded = state.uploaded
        skipped = state.skipped
        failed = state.failed
        lastRun = state.lastRun
        status = settings.isEnabled ? .idle : .off
        // A run that was killed leaves its staged copies behind, and the
        // multipart bodies of the transfers it had started used to stay
        // forever: every launch could add another copy of the library and
        // fill the device. The bodies a live transfer still reads are kept;
        // everything else is dropped.
        let referenced = Set(
            queue.flatMap { $0.scratch ?? [] }
                .map(\.standardizedFileURL)
        )
        Self.purgeStaging(keeping: referenced)
        MNGAPIClient.purgeUploadScratch(keeping: referenced)
        observePressure()
        applyPerformance()
    }

    /// Stop staging new files when iOS is short of memory or the phone is
    /// hot. An iPhone 11 Pro Max asked to upload a large backlog can reach a
    /// memory warning and a serious thermal state; continuing to decode
    /// photos at that point is what freezes the app.
    private func observePressure() {
        let center = NotificationCenter.default
        // The battery level is read by `pauseReason`. Enabling monitoring is
        // cheap and the diagnostics report already reads the same value.
        UIDevice.current.isBatteryMonitoringEnabled = true
        pressureObservers.append(
            center.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    // A disabled backup is not staging anything, so a warning
                    // must not arm a pause that would delay the next enable.
                    guard let self, self.settings.isEnabled else { return }
                    self.memoryPressureUntil = Date().addingTimeInterval(60)
                    Diagnostics.shared.record("backup paused memory warning")
                    self.scheduleResume(after: 60)
                }
            }
        )
        pressureObservers.append(
            center.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.thermalStateChanged()
                }
            }
        )
    }

    private func thermalStateChanged() {
        let state = ProcessInfo.processInfo.thermalState
        Diagnostics.shared.record("backup thermal=\(Self.thermalName(state))")
        guard isThermallyThrottled else {
            pumpIfPossible()
            return
        }
        // Do not let a pending retry start while the phone is still hot.
        resumeTask?.cancel()
    }

    /// Whether new files must not be staged right now.
    private func pauseReason() -> String? {
        if let until = memoryPressureUntil, until > Date() {
            return "memory"
        }
        if let until = diskPressureUntil, until > Date() {
            return "disk"
        }
        if Diagnostics.memoryFootprintMB() >= activeProfile.memoryCeilingMB {
            return "footprint"
        }
        if isThermallyThrottled {
            return "thermal"
        }
        // A worn battery can shut the phone down when a video export draws a
        // lot of current. Photos are cheap; stopping the whole pump below 20%
        // is the difference between a paused backup and a reboot.
        if isBatteryLow {
            return "battery"
        }
        // Writing the multipart body needs one more copy of the file. Leave
        // room for the system itself and for the scratch file.
        if Self.freeDiskBytes() < Self.minimumFreeDiskBytes {
            return "disk"
        }
        return nil
    }

    private var isBatteryLow: Bool {
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled {
            device.isBatteryMonitoringEnabled = true
        }
        guard device.batteryState == .unplugged else { return false }
        return device.batteryLevel >= 0 && device.batteryLevel < 0.20
    }

    private var isThermallyThrottled: Bool {
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            return true
        case .nominal, .fair:
            return false
        @unknown default:
            // A state this build does not know is treated like a hot one:
            // skipping a backup round costs nothing, a frozen phone does.
            return true
        }
    }

    private static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private func scheduleResume(after seconds: TimeInterval) {
        guard settings.isEnabled else { return }
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            // Run the scan again, not only the uploader: a run that was
            // paused before it scanned must still fill the queue.
            await self?.run()
        }
    }

    // MARK: - Settings

    var isEnabled: Bool { settings.isEnabled }
    var wifiOnly: Bool { settings.wifiOnly }
    var includeVideos: Bool { settings.includeVideos }
    var performance: Performance { settings.performance }
    var pendingCount: Int { queue.count }

    func setEnabled(_ value: Bool) {
        Diagnostics.shared.record("backup enabled=\(value)")
        settings.isEnabled = value
        saveSettings()
        status = value ? .idle : .off
        if value {
            startObserving()
            BackgroundTaskCoordinator.shared.schedule()
        } else {
            stopObserving()
        }
    }

    func setWifiOnly(_ value: Bool) {
        settings.wifiOnly = value
        saveSettings()
    }

    func setIncludeVideos(_ value: Bool) {
        settings.includeVideos = value
        saveSettings()
    }

    func setPerformance(_ value: Performance) {
        guard settings.performance != value else { return }
        settings.performance = value
        saveSettings()
        applyPerformance()
        Diagnostics.shared.record(
            "backup performance=\(value.rawValue) "
                + "inFlight=\(activeProfile.inFlight) "
                + "ceiling=\(activeProfile.memoryCeilingMB)MB"
        )
        // A stronger mode can start the next files immediately; a slower one
        // simply lets the running transfers finish.
        pumpIfPossible()
    }

    /// Apply the thumbnail-cache part of the performance profile.
    private func applyPerformance() {
        let profile = activeProfile
        ThumbCache.shared.applyLimits(
            count: profile.thumbnailCount,
            costMB: profile.thumbnailCostMB
        )
    }

    // MARK: - Library changes

    /// Watch the photo library so a new photo is backed up within minutes
    /// instead of at the next background window.
    func startObserving() {
        guard settings.isEnabled else { return }
        guard changeObserver == nil else { return }
        let observer = PhotoLibraryObserver { [weak self] in
            Task { @MainActor in
                await self?.run()
            }
        }
        // The observer has to stay registered, so it is kept alive next to
        // the observer itself. The Photos API takes the observer without a
        // label.
        PHPhotoLibrary.shared().register(observer)
        changeObserver = observer
    }

    func stopObserving() {
        guard let observer = changeObserver else { return }
        PHPhotoLibrary.shared().unregisterChangeObserver(observer)
        changeObserver = nil
    }

    // MARK: - Permission

    /// The photo library permission the automatic backup needs.
    ///
    /// The picker used by "Lưu vào thư viện" runs out of process and needs no
    /// permission, but an automatic backup has to read the library itself.
    func requestAuthorization() async -> PHAuthorizationStatus {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            let granted = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            Diagnostics.shared.record("backup permission=\(granted.rawValue)")
            return granted
        }
        Diagnostics.shared.record("backup permission=\(status.rawValue)")
        return status
    }

    var authorizationStatus: PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    var hasPermission: Bool {
        let status = authorizationStatus
        return status == .authorized || status == .limited
    }

    // MARK: - Running

    /// Pick up new photos and hand them to the uploader.
    ///
    /// The call is safe to make from a background task: it never touches the
    /// user interface and it returns as soon as the queue is filled.
    @discardableResult
    func run() async -> Bool {
        guard settings.isEnabled else { return false }
        guard let client = await resolveClient() else { return false }
        guard hasPermission else {
            status = .waitingForPermission
            return false
        }

        // A run that is already going on must not start a second one.
        guard runTask == nil else { return true }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performRun(client: client)
        }
        runTask = task
        await task.value
        runTask = nil
        return true
    }

    /// The client of the signed-in session.
    ///
    /// The engine can rebuild it after a relaunch: the server is in the
    /// defaults and the session cookie is in the shared jar. This is what lets
    /// a background run work when iOS woke the app up without the user
    /// opening it.
    private func resolveClient() async -> MNGAPIClient? {
        if let client { return client }
        guard let saved = UserDefaults.standard.string(forKey: SessionStore.serverKey),
              let server = MNGServer(string: saved)
        else {
            return nil
        }
        let client = MNGAPIClient(server: server)
        do {
            // The call refreshes the CSRF token the upload needs.
            _ = try await client.me()
        } catch {
            return nil
        }
        self.client = client
        return client
    }

    private func performRun(client: MNGAPIClient) async {
        Diagnostics.shared.record(
            "backup run start queue=\(queue.count) inFlight=\(inFlightJobs) "
                + "profile=\(settings.performance.rawValue) "
                + "inFlightLimit=\(activeProfile.inFlight) "
                + "ceiling=\(activeProfile.memoryCeilingMB)MB"
        )
        status = .scanning
        // The scan is metadata-only and always runs, even when the phone is
        // short of memory or hot: the person still has to see how many files
        // are waiting, and an empty queue must not look like "nothing to back
        // up". Only staging decodes a photo, so the pause starts at
        // `pumpUploads`.

        // A task the system no longer knows about must not block the queue.
        //
        // This is a launch-time check, not a check of every run: the
        // background session reconnects asynchronously, and a task that is
        // still running must never be treated as gone. It used to be done on
        // every scan and the body files of those tasks were deleted, so the
        // system closed the upload after the first few kilobytes. Seafile
        // then waited for the rest of the announced length for an hour while
        // holding one of its six WebDAV workers, and every owner's uploads
        // queued behind the stalled ones.
        if !reconciled {
            reconciled = true
            // The background session reconnects asynchronously after a
            // relaunch. Give it a moment before deciding that a task it may
            // still run is gone; a false negative only re-queues the job, but
            // it is cheap to avoid.
            try? await Task.sleep(for: .seconds(5))
            await reconcileRunningTasks()
        }
        let scanSince = scannedUntil
        let discovered = discover()
        merge(discovered)
        pruneHandled()
        let sinceText = scanSince.map { String(Int($0.timeIntervalSince1970)) } ?? "all"
        Diagnostics.shared.record(
            "backup scan discovered=\(discovered.count) queue=\(queue.count) "
                + "since=\(sinceText) handled=\(handled.count)"
        )

        let due = queue.filter { job in
            guard job.taskIDs.isEmpty else { return false }
            guard let next = job.nextAttempt else { return true }
            return next <= Date()
        }
        guard !due.isEmpty else {
            Diagnostics.shared.record("backup run idle queue=\(queue.count)")
            status = .idle
            lastRun = Date()
            saveState()
            return
        }

        await pumpUploads(client: client)
        lastRun = Date()
        status = .idle
        saveState()
        Diagnostics.shared.record("backup run done queue=\(queue.count)")
    }

    /// Hand the next few due jobs to the background session.
    ///
    /// Staging copies a file and writing the multipart envelope copies it
    /// again, so a pass that staged the whole queue could hold every photo on
    /// the device twice. Only a few jobs are in flight at once; a completion
    /// starts the next one.
    private func pumpUploads(client: MNGAPIClient) async {
        guard settings.isEnabled, !isPumping else { return }
        if let reason = pauseReason() {
            Diagnostics.shared.record("backup pump paused reason=\(reason)")
            scheduleResume(after: 60)
            return
        }
        let slots = activeProfile.inFlight - inFlightJobs
        guard slots > 0 else { return }
        let dueCount = queue.reduce(0) { count, job in
            guard job.taskIDs.isEmpty else { return count }
            guard let next = job.nextAttempt else { return count + 1 }
            return next <= Date() ? count + 1 : count
        }
        guard dueCount > 0 else { return }
        Diagnostics.shared.record(
            "backup pump slots=\(slots) due=\(dueCount) inFlight=\(inFlightJobs)"
        )

        isPumping = true
        var enqueued = 0
        let total = min(dueCount, slots)
        // Keep taking jobs until the slots are really filled. A job that is
        // already in the library, unreadable, or fails before the transfer
        // starts never becomes an in-flight task; stopping after `slots`
        // candidates would leave the queue waiting for a completion that
        // never comes. Only a real enqueue counts against the limit.
        while settings.isEnabled, inFlightJobs < activeProfile.inFlight {
            // A video export and its two file copies are the heaviest work the
            // app does. One at a time keeps an old phone from overheating or
            // running out of space while two videos are staged.
            guard let job = nextDueJob(includeVideos: inFlightVideoJobs < 1) else { break }
            if let reason = pauseReason() {
                Diagnostics.shared.record("backup pump stopped reason=\(reason)")
                if reason == "disk" {
                    lastError = Strings.backupFailed(Strings.backupFailedDiskLow)
                }
                scheduleResume(after: 60)
                break
            }
            if await upload(job: job, client: client) {
                enqueued += 1
                status = .uploading(done: enqueued, total: max(total, enqueued))
            }
        }
        isPumping = false
        lastRun = Date()
        status = .idle
        saveState()
        // A completion may have freed a slot while this pass was finishing;
        // it called `pumpIfPossible` while `isPumping` was still true.
        if nextDueJob(includeVideos: inFlightVideoJobs < 1) != nil {
            pumpIfPossible()
        }
    }

    /// The first job that is due and has no running transfer.
    ///
    /// Only one video may be in flight, so the caller can exclude them while
    /// another one is staging or uploading.
    private func nextDueJob(includeVideos: Bool = true) -> Job? {
        queue.first { job in
            guard job.taskIDs.isEmpty else { return false }
            if !includeVideos, job.mime.hasPrefix("video/") { return false }
            guard let next = job.nextAttempt else { return true }
            return next <= Date()
        }
    }

    /// The jobs whose files the system is transferring right now.
    private var inFlightJobs: Int {
        queue.reduce(0) { $0 + ($1.taskIDs.isEmpty ? 0 : 1) }
    }

    /// Videos use far more memory and disk I/O than photos during their
    /// export and copy, so they never overlap even on the high profile.
    private var inFlightVideoJobs: Int {
        queue.reduce(0) { count, job in
            count + ((!job.taskIDs.isEmpty && job.mime.hasPrefix("video/")) ? 1 : 0)
        }
    }

    /// Start the next transfers after one of the in-flight jobs settled.
    private func pumpIfPossible() {
        guard settings.isEnabled, !isPumping, inFlightJobs < activeProfile.inFlight
        else { return }
        if let reason = pauseReason() {
            // Freeing space and plugging the phone in have no notification
            // that would restart the pump, so poll again in a minute.
            if reason == "disk" || reason == "battery" {
                scheduleResume(after: 60)
            }
            return
        }
        Task { @MainActor [weak self] in
            guard let self, let client = await self.resolveClient() else { return }
            await self.pumpUploads(client: client)
        }
    }

    /// Drop the task ids of the transfers the system does not run any more.
    ///
    /// The task identifier of a background session is only unique inside one
    /// session instance, so the ids of a relaunch do not match. The job id in
    /// the task description does, so the running tasks are matched by it.
    ///
    /// The multipart body is deliberately kept. The task list is the only
    /// proof that a body is unused, and deleting one that a transfer is still
    /// reading truncates the upload. The bodies are removed when the job
    /// settles, and a launch purges the ones no job references.
    private func reconcileRunningTasks() async {
        let running = await BackgroundUploadSession.shared.runningJobIDs()
        var changed = false
        for index in queue.indices where !queue[index].taskIDs.isEmpty {
            if !running.contains(queue[index].id) {
                queue[index].taskIDs.removeAll()
                changed = true
            }
        }
        if changed {
            saveState()
        }
    }

    /// The photos that are newer than the last scan.
    private func discover() -> [Job] {
        let options = PHFetchOptions()
        if let scannedUntil {
            // The boundary is inclusive: a Live Photo still and its movie
            // share the capture date and must both be found.
            options.predicate = NSPredicate(
                format: "creationDate >= %@",
                scannedUntil as NSDate
            )
        }
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

        var jobs: [Job] = []
        PHAsset.fetchAssets(with: .image, options: options)
            .enumerateObjects { asset, _, _ in
                jobs.append(Self.job(for: asset, isVideo: false))
            }
        if settings.includeVideos {
            PHAsset.fetchAssets(with: .video, options: options)
                .enumerateObjects { asset, _, _ in
                    jobs.append(Self.job(for: asset, isVideo: true))
                }
        }
        // The scan boundary moves to the newest photo that was seen.
        if let newest = jobs.map(\.creationDate).max() {
            scannedUntil = newest
        }
        return jobs
    }

    /// Add the newly discovered assets to the queue.
    private func merge(_ discovered: [Job]) {
        var known = Set(queue.map(\.localIdentifier))
        for job in discovered where !known.contains(job.localIdentifier) {
            // An asset that is already in the library is not sent again.
            if handled[job.localIdentifier] != nil { continue }
            queue.append(job)
            known.insert(job.localIdentifier)
        }
        queue.sort { $0.creationDate < $1.creationDate }
    }

    /// Only the assets near the scan boundary have to be remembered; the older
    /// ones are never discovered again.
    private func pruneHandled() {
        guard let boundary = scannedUntil else { return }
        handled = handled.filter { $0.value >= boundary }
    }

    private static func job(for asset: PHAsset, isVideo: Bool) -> Job {
        let resources = PHAssetResource.assetResources(for: asset)
        let primary = resources.first {
            isVideo ? $0.type == .video : $0.type == .photo
        } ?? resources.first
        let name = primary?.originalFilename
            ?? (isVideo
                ? "video-\(asset.localIdentifier).mov"
                : "IMG-\(asset.localIdentifier).jpg")
        let isLive = !isVideo && resources.contains { $0.type == .pairedVideo }
        return Job(
            id: UUID(),
            localIdentifier: asset.localIdentifier,
            name: name,
            mime: mime(for: name, isVideo: isVideo),
            creationDate: asset.creationDate ?? Date(),
            isLivePhoto: isLive,
            taskIDs: [],
            attempts: 0,
            nextAttempt: nil
        )
    }

    private static func mime(for name: String, isVideo: Bool) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "heic", "heif": return "image/heic"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "mov": return "video/quicktime"
        case "m4v", "mp4", "3gp": return "video/mp4"
        default: return isVideo ? "video/mp4" : "image/jpeg"
        }
    }

    // MARK: - Staging and uploading

    /// Write the original file of an asset into the staging directory.
    ///
    /// A Live Photo produces two files: the still and its paired movie. They
    /// share a stem, so the worker pairs them into a Live Photo again.
    private func stage(_ job: Job) async -> [StagedFile] {
        guard let asset = PHAsset.fetchAssets(
            withLocalIdentifiers: [job.localIdentifier],
            options: nil
        ).firstObject else {
            return []
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let wanted: [PHAssetResource]
        if job.isLivePhoto {
            wanted = resources.filter { $0.type == .photo || $0.type == .pairedVideo }
        } else {
            wanted = Array(resources.prefix(1))
        }
        guard !wanted.isEmpty else { return [] }

        var staged: [StagedFile] = []
        for resource in wanted {
            let name = resource.originalFilename
            guard let target = await Self.write(
                resource: resource,
                to: Self.stagingURL(for: name)
            ) else {
                continue
            }
            let isCompanion = resource.type == .pairedVideo
            let fileName = isCompanion
                ? "\(MNGNames.stem(of: job.name)).mov"
                : job.name
            let file = StagedFile(
                name: fileName,
                mime: Self.mime(for: fileName, isVideo: isCompanion),
                url: target,
                size: Self.fileSize(of: target)
            )
            // An asset that is still in iCloud can be written out as a
            // shorter file without an error. Uploading it would put a photo
            // in the library that no viewer can open, because the multipart
            // length matches the truncated export: the server has no way to
            // tell the difference. Open the file here instead and let the
            // next attempt ask Photos again.
            guard await Self.isReadable(file) else {
                try? FileManager.default.removeItem(at: target)
                continue
            }
            staged.append(file)
        }
        let stagedBytes = staged.reduce(Int64(0)) { $0 + $1.size }
        Diagnostics.shared.record(
            "backup staged name=\(job.name) files=\(staged.count) "
                + "bytes=\(stagedBytes) "
                + "footprint=\(Diagnostics.memoryFootprintMB())MB"
        )
        return staged
    }

    /// Whether the file Photos exported can actually be opened.
    private static func isReadable(_ file: StagedFile) async -> Bool {
        // A RAW negative is a valid photo even when ImageIO cannot decode it
        // without a RAW filter; do not reject those.
        let raw = ["dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2"]
        if raw.contains(file.url.pathExtension.lowercased()) {
            return true
        }
        if file.mime.hasPrefix("video/") {
            let asset = AVURLAsset(url: file.url)
            guard let playable = try? await asset.load(.isPlayable), playable,
                  let duration = try? await asset.load(.duration),
                  duration.isNumeric, duration.seconds > 0,
                  let tracks = try? await asset.loadTracks(withMediaType: .video),
                  !tracks.isEmpty
            else {
                return false
            }
            return true
        }
        let url = file.url
        return await Task.detached(priority: .utility) {
            autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      CGImageSourceGetCount(source) > 0
                else {
                    return false
                }
                // A source that is still arriving, or that was cut short,
                // reports an invalid status. Reject the clear failures
                // before decoding; a header that is still being parsed is
                // left to the decode below.
                switch CGImageSourceGetStatus(source) {
                case .statusUnexpectedEOF, .statusInvalidData, .statusUnknownType:
                    return false
                default:
                    break
                }
                // Decode a downscaled copy, not the full bitmap. A panorama
                // can be more than a hundred megabytes once decoded, and that
                // spike pushed an iPhone 11 Pro Max into memory warnings and
                // froze the main thread while the backup was running.
                //
                // `CreateThumbnailFromImageAlways` still reads the primary
                // image data instead of the embedded thumbnail, so a file
                // that was truncated during the iCloud export fails here.
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1024,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                return CGImageSourceCreateThumbnailAtIndex(
                    source,
                    0,
                    options as CFDictionary
                ) != nil
            }
        }.value
    }

    /// The staging directory.
    ///
    /// It lives in Application Support, not in the temporary directory: the
    /// system may purge the temporary directory while the app is not running,
    /// and the upload still has to find the file.
    static var stagingDirectory: URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let directory = base.appendingPathComponent("mng-backup-stage", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        // The staged files are copies, not user data.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = directory
        try? mutable.setResourceValues(values)
        return directory
    }

    static func purgeStaging(keeping: Set<URL> = []) {
        let directory = stagingDirectory
        let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        for url in contents ?? [] where !keeping.contains(url.standardizedFileURL) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func stagingURL(for name: String) -> URL {
        stagingDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension((name as NSString).pathExtension)
    }

    /// The size of a written file, in bytes.
    ///
    /// The Photos framework does not expose the size of a resource on every
    /// supported system, so the size of the copy that is uploaded is read
    /// from the file itself.
    private static func fileSize(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    /// The space left on the volume that holds the staging copies.
    ///
    /// `volumeAvailableCapacityForImportantUsage` counts purgeable caches as
    /// free, so a video copy could still run out of space. The plain available
    /// capacity is what a write can actually use.
    private static func freeDiskBytes() -> Int64 {
        let values = try? stagingDirectory.resourceValues(
            forKeys: [.volumeAvailableCapacityKey]
        )
        return Int64(values?.volumeAvailableCapacity ?? 0)
    }

    /// The room that must remain after the staged copy, for the multipart
    /// body and for iOS itself.
    private static let minimumFreeDiskBytes: Int64 = 1_073_741_824

    private static func write(
        resource: PHAssetResource,
        to url: URL
    ) async -> URL? {
        // "Optimize iPhone Storage" keeps the original in iCloud. Without
        // network access the resource manager refuses to write such an asset,
        // which surfaced as "không đọc được ảnh trên máy" even though the
        // photo is fine. Allowing the download makes the backup work for a
        // library that is not fully on the device.
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        // The continuation type is spelled out: with a concrete `options`
        // value the compiler could no longer infer it from the two
        // `resume(returning:)` calls, and reported "generic parameter 'T'
        // could not be inferred" instead of a useful message.
        return await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
            PHAssetResourceManager.default().writeData(
                for: resource,
                toFile: url,
                options: options,
                completionHandler: { error in
                    if error != nil {
                        try? FileManager.default.removeItem(at: url)
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: url)
                }
            )
        }
    }

    /// Stage one job and hand it to the background session.
    ///
    /// Returns `true` only when at least one transfer was actually handed to
    /// the system. A job that is already in the library, cannot be read, or
    /// fails while its body is prepared returns `false`, so the caller can
    /// move on to the next photo instead of waiting for a completion.
    @discardableResult
    private func upload(job: Job, client: MNGAPIClient) async -> Bool {
        // A previous attempt left its scratch files behind. The job has no
        // running task here, so nothing reads them any more.
        removeStagedFiles(job.id)
        let staged = await stage(job)
        guard !staged.isEmpty else {
            Diagnostics.shared.record("backup unreadable name=\(job.name)")
            recordFailure(job, reason: Strings.backupFailedUnreadable)
            return false
        }

        // The server knows what is already in the library; asking it first
        // saves the transfer of a photo the user uploaded from another
        // device. The size of the staged file is the size the server would
        // get, so it is the one the match compares against. A Live Photo is
        // matched on its still, not on the companion movie.
        let size = staged.first { $0.name == job.name }?.size ?? staged[0].size
        // A phone names its photos `IMG_1234.HEIC`, so the name carries no
        // date and the capture date has to travel with the upload; the
        // server would otherwise file the photo under the time of the upload.
        let takenAt = MNGNames.takenAt(
            from: job.name,
            mtime: job.creationDate.timeIntervalSince1970 > 0
                ? MNGNames.captureTimestamp(from: job.creationDate)
                : 0
        )
        if takenAt > 0, size > 0,
           (try? await client.mediaMatch(takenAt: takenAt, size: size)) == true {
            Diagnostics.shared.record("backup already present name=\(job.name)")
            skipped += 1
            markHandled(job)
            // The copies written for this attempt were never handed to the
            // session, so they are not in `stagedFiles` yet. Remove them here
            // instead of leaving one photo per skipped job on the device.
            staged.forEach { try? FileManager.default.removeItem(at: $0.url) }
            removeStagedFiles(job.id)
            removeFromQueue(job.id)
            saveState()
            return false
        }

        // The multipart envelope is a second full copy of the file. On a phone
        // that is almost full, letting that copy run can fill the data volume
        // and take the whole system down with it. Check the space again after
        // staging, when the real size is known.
        let stagedBytes = staged.reduce(Int64(0)) { $0 + $1.size }
        let freeBytes = Self.freeDiskBytes()
        let neededBytes = stagedBytes + Self.minimumFreeDiskBytes
        if freeBytes < neededBytes {
            Diagnostics.shared.record(
                "backup disk low free=\(freeBytes) need=\(neededBytes) name=\(job.name)"
            )
            staged.forEach { try? FileManager.default.removeItem(at: $0.url) }
            removeStagedFiles(job.id)
            lastError = Strings.backupFailed(Strings.backupFailedDiskLow)
            diskPressureUntil = Date().addingTimeInterval(5 * 60)
            scheduleResume(after: 5 * 60)
            return false
        }

        // The bodies are all prepared before the first transfer starts, so
        // the queue knows every part when the first completion arrives. A
        // completion of the first half of a Live Photo must not decide that
        // the job is done while the second half is still being prepared.
        //
        // The scratch files are remembered before the first transfer starts,
        // so they are removed even when a later part fails.
        var owned = staged.map(\.url)
        var preparedParts: [(request: URLRequest, bodyFile: URL)] = []
        do {
            for file in staged {
                // The capture date travels with the upload: a phone names its
                // photos `IMG_1234.HEIC`, so the name carries no date and the
                // server would file the photo under the time of the upload.
                let prepared = try await client.mediaUploadRequest(
                    name: file.name,
                    fileURL: file.url,
                    mime: file.mime,
                    takenAt: takenAt
                )
                // The multipart body carries the bytes now. Dropping the
                // staged copy keeps a queued backup at one copy per file
                // instead of two, which is what filled the device.
                try? FileManager.default.removeItem(at: file.url)
                owned.removeAll {
                    $0.standardizedFileURL == file.url.standardizedFileURL
                }
                owned.append(prepared.bodyFile)
                preparedParts.append((prepared.request, prepared.bodyFile))
            }
        } catch {
            // Nothing was handed to the session, so every scratch file of
            // this attempt can go. The next attempt stages a fresh copy.
            owned.forEach { try? FileManager.default.removeItem(at: $0) }
            recordFailure(job, reason: Strings.backupFailedPrepare)
            return false
        }

        stagedFiles[job.id] = preparedParts.map(\.bodyFile)
        Diagnostics.shared.record(
            "backup prepared name=\(job.name) parts=\(preparedParts.count) "
                + "footprint=\(Diagnostics.memoryFootprintMB())MB"
        )
        // The state has to reference the bodies before the session starts
        // reading them. If the app is killed between the enqueue and the
        // bookkeeping, the launch purge works from this list; a body that is
        // missing here would be deleted while the system still uploads it and
        // the cloud would wait for the rest of the announced size.
        if let index = queue.firstIndex(where: { $0.id == job.id }) {
            var scratch = queue[index].scratch ?? []
            scratch.append(contentsOf: preparedParts.map(\.bodyFile))
            queue[index].scratch = scratch
            saveState()
        }
        for part in preparedParts {
            BackgroundUploadSession.shared.enqueue(
                jobID: job.id,
                request: part.request,
                bodyFile: part.bodyFile
            ) { [weak self] taskID in
                self?.addTaskID(taskID, for: job.id)
            }
        }
        Diagnostics.shared.record(
            "backup enqueued name=\(job.name) parts=\(preparedParts.count)"
        )
        return true
    }

    private func addTaskID(_ taskID: Int, for jobID: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == jobID }) else { return }
        queue[index].taskIDs.insert(taskID)
        saveState()
    }

    private func markHandled(_ job: Job) {
        handled[job.localIdentifier] = job.creationDate
    }

    private func recordFailure(_ job: Job, reason: String) {
        guard let index = queue.firstIndex(where: { $0.id == job.id }) else { return }
        Diagnostics.shared.record(
            "backup failure name=\(job.name) attempt=\(queue[index].attempts + 1) "
                + "reason=\(reason)"
        )
        queue[index].attempts += 1
        if queue[index].attempts >= Self.maximumAttempts {
            // The file cannot be read (it may live only in iCloud); give up
            // instead of retrying forever.
            failed += 1
            removeFromQueue(job.id)
            lastError = Strings.backupFailed(Strings.backupFailedGivingUp)
            status = .failed(lastError ?? reason)
            return
        }
        // A transient failure waits a little longer every time.
        let delay = min(
            6 * 60 * 60,
            60 * pow(2.0, Double(min(queue[index].attempts, 6)))
        )
        queue[index].nextAttempt = Date().addingTimeInterval(delay)
        // The failure is visible: a photo that waits in the queue without a
        // reason looks like it is still being uploaded.
        lastError = Strings.backupFailed(reason)
        status = .failed(lastError ?? reason)
        saveState()
    }

    private func removeFromQueue(_ id: UUID) {
        removeStagedFiles(id)
        queue.removeAll { $0.id == id }
    }

    /// Remove the scratch files of a job.
    ///
    /// The multipart bodies are also in `Job.scratch`, because a relaunch
    /// has no in-memory list but still has to be able to delete them.
    private func removeStagedFiles(_ id: UUID) {
        stagedFiles[id]?.forEach { try? FileManager.default.removeItem(at: $0) }
        stagedFiles[id] = nil
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].scratch?.forEach { try? FileManager.default.removeItem(at: $0) }
        queue[index].scratch = []
    }

    // MARK: - Completion

    /// The background session finished one upload.
    ///
    /// `statusCode` is the answer of the server, so a refused session can be
    /// told apart from a refused file.
    func handleCompletion(jobID: UUID, taskID: Int, succeeded: Bool, statusCode: Int = 0) {
        guard let index = queue.firstIndex(where: { $0.id == jobID }) else { return }
        // A completion of a task this job does not know any more is stale.
        guard queue[index].taskIDs.remove(taskID) != nil else { return }
        Diagnostics.shared.record(
            "backup completion name=\(queue[index].name) "
                + "succeeded=\(succeeded) status=\(statusCode) "
                + "attempt=\(queue[index].attempts + 1)"
        )
        if queue[index].taskIDs.isEmpty {
            // The system is done with the body of this attempt. The next
            // attempt stages a fresh one, so keeping it would leave a copy
            // of the photo on the device while the job waits for a retry.
            removeStagedFiles(jobID)
        }
        if succeeded {
            // The job is only done when every part of it arrived; a Live Photo
            // is two files.
            if queue[index].taskIDs.isEmpty {
                uploaded += 1
                markHandled(queue[index])
                removeFromQueue(jobID)
                lastError = nil
            }
            if status != .off {
                status = .idle
            }
            saveState()
            pumpIfPossible()
            return
        }
        queue[index].attempts += 1
        // A session that ended is not a file that is refused: the user has
        // to sign in again, so the message has to say so.
        let reason = statusCode == 401 || statusCode == 403
            ? Strings.backupFailedUnauthorized
            : Strings.backupFailedRetry
        if queue[index].attempts >= Self.maximumAttempts {
            failed += 1
            removeFromQueue(jobID)
            // The photo is given up on, so the reason belongs in the status.
            lastError = Strings.backupFailed(Strings.backupFailedGivingUp)
        } else {
            let delay = min(
                6 * 60 * 60,
                60 * pow(2.0, Double(min(queue[index].attempts, 6)))
            )
            queue[index].nextAttempt = Date().addingTimeInterval(delay)
            // The backup runs in the background, so a failure has to be
            // visible. Without it the photos look like they are still
            // waiting and nobody knows that the server refused them.
            lastError = Strings.backupFailed(reason)
        }
        status = .failed(lastError ?? Strings.backupFailed(reason))
        saveState()
        pumpIfPossible()
    }

    // MARK: - Persistence

    /// The version of the bookkeeping.
    ///
    /// The photos that were backed up before the capture date travelled with
    /// the upload are filed under the time of the upload. When the version
    /// changes, the scan starts over, so every photo is offered to the
    /// server again; the server recognises the file that is already in the
    /// library and refreshes its date.
    private static let stateVersion = 2

    private struct State: Codable {
        var version: Int
        var jobs: [Job] = []
        var scannedUntil: Date?
        var handled: [String: Date] = [:]
        var uploaded = 0
        var skipped = 0
        var failed = 0
        var lastRun: Date?

        init(
            fresh: Void = (),
            jobs: [Job] = [],
            scannedUntil: Date? = nil,
            handled: [String: Date] = [:],
            uploaded: Int = 0,
            skipped: Int = 0,
            failed: Int = 0,
            lastRun: Date? = nil
        ) {
            version = PhotoBackupEngine.stateVersion
            self.jobs = jobs
            self.scannedUntil = scannedUntil
            self.handled = handled
            self.uploaded = uploaded
            self.skipped = skipped
            self.failed = failed
            self.lastRun = lastRun
        }

        /// A state file without the version comes from an app that filed the
        /// photos under the time of the upload, so it counts as the oldest
        /// version and the library is scanned again.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            jobs = try container.decodeIfPresent([Job].self, forKey: .jobs) ?? []
            scannedUntil = try container.decodeIfPresent(Date.self, forKey: .scannedUntil)
            handled = try container.decodeIfPresent([String: Date].self, forKey: .handled) ?? [:]
            uploaded = try container.decodeIfPresent(Int.self, forKey: .uploaded) ?? 0
            skipped = try container.decodeIfPresent(Int.self, forKey: .skipped) ?? 0
            failed = try container.decodeIfPresent(Int.self, forKey: .failed) ?? 0
            lastRun = try container.decodeIfPresent(Date.self, forKey: .lastRun)
        }
    }

    private static var stateURL: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mng-backup-state.json")
    }

    private func saveState() {
        let state = State(
            fresh: (),
            jobs: queue,
            scannedUntil: scannedUntil,
            handled: handled,
            uploaded: uploaded,
            skipped: skipped,
            failed: failed,
            lastRun: lastRun
        )
        guard let data = try? JSONEncoder().encode(state) else { return }
        let url = Self.stateURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }

    private static func loadState() -> State {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(State.self, from: data)
        else {
            return State(fresh: ())
        }
        guard state.version == stateVersion else {
            // The bookkeeping of an older version cannot be trusted, so the
            // library is scanned again from the start.
            return State(fresh: ())
        }
        return state
    }

    private func saveSettings() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: Settings.storageKey)
    }

    private static func loadSettings() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: Settings.storageKey),
              let settings = try? JSONDecoder().decode(Settings.self, from: data)
        else {
            return Settings()
        }
        return settings
    }
}

/// One file that is about to be uploaded.
struct StagedFile {
    let name: String
    let mime: String
    let url: URL
    /// The size of the written file, which is the size the server gets.
    let size: Int64
}

/// Watches the photo library for new assets.
private final class PhotoLibraryObserver: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        onChange()
    }
}
