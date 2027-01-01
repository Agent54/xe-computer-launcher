import AppKit
import LauncherMaintenance

/// The directories shown in the warning are the only ones approved for moving.
struct BrowserProfileArchive {
    private let data: AnchoredDirectory
    private let profiles: AnchoredDirectory
    private let folders: [AnchoredDirectory]
    var names: [String] { folders.map { $0.url.lastPathComponent } }

    init?(data: AnchoredDirectory, selectedProfile: String) throws {
        guard try data.names().contains("profiles") else { return nil }
        let profiles = try AnchoredDirectory(childOf: data, name: "profiles")
        var reserved = Set(ExternalState.systemBrowsers.map(\.variant))
        reserved.formUnion(["default", selectedProfile.lowercased()])
        var folders: [AnchoredDirectory] = []
        for name in try profiles.names().sorted() where !name.hasPrefix(".") && !reserved.contains(name.lowercased()) {
            guard let folder = try? AnchoredDirectory(childOf: profiles, name: name),
                  (try? AnchoredDirectory(childOf: folder, name: "Default")) != nil,
                  (try? folder.url.appendingPathComponent("Local State").resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { continue }
            folders.append(folder)
        }
        guard !folders.isEmpty else { return nil }
        self.data = data
        self.profiles = profiles
        self.folders = folders
    }

    @MainActor
    func ask() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Older Browser Profiles Found"
        alert.informativeText = """
            Xe Launcher now shares one browser profile per engine. These older profiles no longer appear in the Environment menu:

            \(names.map { "• " + $0 }.joined(separator: "\n"))

            Archive moves these folders, including their sign-ins and local app data, into a dated folder under \(data.url.path)/archive. A text file records their original paths and matching Xe Computer app shims.

            Nothing is merged into your current profiles. Existing shortcuts stay in place and will no longer find the moved data. Xe Launcher cannot restore these profiles automatically.

            Choose Not Now to leave everything in place and continue startup.
            """
        alert.addButton(withTitle: "Archive Old Profiles")
        alert.addButton(withTitle: "Not Now").keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    func archive(applications: URL) throws -> URL {
        try profiles.validate()
        try profiles.requirePrivateOwner()
        for folder in folders { try folder.validate() }
        let notes = inventory(applications: applications)
        let (_, archive) = try ApplicationMaintenance.createArchive(in: data)
        let destination = try AnchoredDirectory(childOf: archive, name: "profiles", create: true)
        var moved: [String] = []
        do {
            for folder in folders {
                try folder.validate()
                try destination.validate()
                let name = folder.url.lastPathComponent
                try profiles.move(name, to: destination, as: name)
                moved.append(name)
                guard try destination.entryIdentity(name) == folder.identity.ancestors.last else {
                    throw MaintenanceFailure("Profile \(name) changed during archival.")
                }
            }
            try archive.validate()
            try notes.write(to: archive.url.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
        } catch {
            var remaining: [String] = []
            for name in moved.reversed() {
                do { try destination.move(name, to: profiles, as: name) }
                catch { remaining.append(name) }
            }
            let result = remaining.isEmpty ? "All profiles are in their original locations."
                : "Profiles still in \(destination.url.path): \(remaining.joined(separator: ", "))."
            throw MaintenanceFailure("Could not archive browser profiles. \(error.localizedDescription)\n\n\(result)")
        }
        return archive.url
    }

    private func inventory(applications: URL) -> String {
        let system = BrowserShim.systemCandidates(in: applications).compactMap(BrowserShim.init)
        var lines = [
            "Xe Launcher browser profiles",
            "These folders held separate browser data before environments began sharing one profile per engine.",
            "The shims listed below were left in place. They still point to the original browser data paths.",
            "Browser executable paths are inferred from shim metadata and may no longer exist."
        ]
        for folder in folders {
            let name = folder.url.lastPathComponent
            lines += ["", "Archived folder: profiles/\(name)", "Original browser --user-data-dir: \(folder.url.path)"]
            let managed = data.url.appendingPathComponent("shims/\(name)")
            lines.append("Launcher shim directory: \(managed.path)")
            let lastVersion = folder.url.appendingPathComponent("Last Version")
            if (try? lastVersion.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
               let version = try? String(contentsOf: lastVersion, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               version.wholeMatch(of: /[0-9]+(\.[0-9]+)+/) != nil {
                lines.append("Last browser version: \(version)")
            }
            if let state = try? Data(contentsOf: folder.url.appendingPathComponent("Local State")),
               let settings = try? JSONSerialization.jsonObject(with: state) as? [String: Any],
               let entries = settings["app_shims"] as? [String: Any], !entries.isEmpty {
                lines.append("Shim IDs registered in Local State: \(entries.keys.sorted().joined(separator: ", "))")
            }
            var paths = BrowserShim.candidates(in: managed)
            // Development shims live one level deeper, grouped by their source URL hash.
            if let root = try? AnchoredDirectory(managed), let children = try? root.names() {
                for child in children where child.wholeMatch(of: /[0-9a-f]{64}/) != nil {
                    if let dir = try? AnchoredDirectory(childOf: root, name: child) {
                        paths += BrowserShim.candidates(in: dir.url)
                    }
                }
            }
            let shims = (system + paths.compactMap(BrowserShim.init)).filter { $0.belongs(to: folder.url) }
            if shims.isEmpty { lines.append("No matching Xe Computer shim found. Browser executable unknown.") }
            for shim in shims.sorted(by: { $0.url.path < $1.url.path }) {
                lines += ["Shim: \(shim.url.path)", "Shim user data: \(shim.userData)",
                          "App: \(shim.shortcut.absoluteString)", "Browser: \(shim.browserID)",
                          "Browser executable: \(shim.browserPath(dataURL: data.url) ?? "unknown")"]
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

private extension BrowserShim {
    func browserPath(dataURL: URL) -> String? {
        if browserID == "net.imput.helium", let version = browserVersion,
           version.wholeMatch(of: /[0-9]+(\.[0-9]+)+/) != nil {
            return heliumVersionedAppURL(dataURL: dataURL, version: version).appendingPathComponent("Contents/MacOS/Helium").path
        }
        guard let browser = ExternalState.systemBrowsers.first(where: { $0.id == browserID }) else { return nil }
        return "/Applications/\(browser.name).app/Contents/MacOS/\(browser.name)"
    }
}
