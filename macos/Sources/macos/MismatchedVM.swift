import AppKit
import Darwin
import Foundation

/// Retires all SmolVM state after an update ships an incompatible runtime image.
/// The whole folder moves as one unit; SmolVM recreates it on its next command.
enum MismatchedVM {
    enum Choice: Sendable {
        case archive
        case replace
        case keep
    }

    static var archivesURL: URL { ExternalState.appDataURL.appendingPathComponent("archive", isDirectory: true) }

    @MainActor
    static func ask(stacksURL: URL) -> Choice {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Container VM Must Be Recreated"
        alert.informativeText = """
            This version of Xe Launcher includes a new VM runtime image. Your existing container VM uses a different image and cannot be started or migrated automatically.

            The new VM starts empty. Data that exists only inside the old VM will not carry over:
            • Docker volumes. Xe Launcher does not back up Docker volumes yet.
            • Docker images, containers, networks and build cache
            • Agent workspaces in /storage/workspaces
            • Builder state and any other changes made inside the VM

            Compose projects in \(stacksURL.path) are stored on this Mac and are kept. Launcher settings and browser profiles are also kept.

            Archive moves the old VM's disks to \(archivesURL.path). The new VM does not use them, and Xe Launcher cannot restore them yet.
            Replace permanently deletes the old VM's disks.

            To keep data from Docker volumes, choose Not Now, export it with the previous Xe Launcher version, and then relaunch this version.
            """
        alert.addButton(withTitle: "Archive Old VM")
        let replace = alert.addButton(withTitle: "Replace Old VM")
        replace.hasDestructiveAction = true
        alert.addButton(withTitle: "Not Now")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .archive
        case .alertSecondButtonReturn: return .replace
        default: return .keep
        }
    }

    /// Moves the stopped VM's state folder to `archive/<datetime>/smol`.
    static func archive(dataURL: URL = SmolVMPaths.dataURL, archivesURL: URL = archivesURL, now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: archivesURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss.SSS"
        let timestamp = formatter.string(from: now)
        var name = timestamp
        var suffix = 1
        var directory = archivesURL.appendingPathComponent(name, isDirectory: true)
        while mkdir(directory.path, 0o700) != 0 {
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            suffix += 1
            name = "\(timestamp)-\(suffix)"
            directory = archivesURL.appendingPathComponent(name, isDirectory: true)
        }
        let destination = directory.appendingPathComponent(dataURL.lastPathComponent, isDirectory: true)
        do { try fm.moveItem(at: dataURL, to: destination) }
        catch {
            try? fm.removeItem(at: directory)
            throw error
        }
        return destination
    }

    /// Detaches the state folder first so a failed deletion cannot leave a
    /// partially deleted VM where SmolVM would find it.
    static func remove(dataURL: URL = SmolVMPaths.dataURL) throws {
        let fm = FileManager.default
        let detached = dataURL.deletingLastPathComponent()
            .appendingPathComponent(".\(dataURL.lastPathComponent)-removing-\(UUID().uuidString)", isDirectory: true)
        try fm.moveItem(at: dataURL, to: detached)
        do { try fm.removeItem(at: detached) }
        catch {
            ExternalState.shared.appendLog("runtime", "The old VM was detached, but \(detached.path) could not be deleted: \(error.localizedDescription)")
        }
    }
}
