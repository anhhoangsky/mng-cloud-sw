import Foundation

/// Drop the temporary copies a previous launch left behind.
///
/// A download for the share sheet, a file staged by the picker and the
/// original behind a preview all live in the temporary directory. The system
/// may purge that directory, but only when the device is already short of
/// room; by then the app has filled the last bytes itself. The launch is a
/// safe place to clear it, because no transfer of a previous process is still
/// reading a temporary file.
///
/// The multipart bodies of background uploads are the exception: a queued
/// transfer reads them after a relaunch. Creating `PhotoBackupEngine` loads
/// the queue and keeps exactly the bodies still referenced by it.
@MainActor
enum StorageCleanup {
    static func run() {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory
        for name in ["mng-share", "mng-backup-pick"] {
            let directory = temporary.appendingPathComponent(name, isDirectory: true)
            let contents = try? manager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
            for url in contents ?? [] {
                try? manager.removeItem(at: url)
            }
        }
        _ = PhotoBackupEngine.shared
    }
}
