import Foundation

/// Chromium numbers app bundles when another profile already owns the base name.
struct BrowserShim {
    let url: URL
    let userData: String
    let browserID: String
    let browserVersion: String?
    let shortcut: URL

    static func systemCandidates(in applications: URL) -> [URL] {
        ["Chromium Apps.localized", "Helium Apps.localized", "Chrome Apps.localized",
         "Chrome Beta Apps.localized", "Chrome Canary Apps.localized"]
            .flatMap { candidates(in: applications.appendingPathComponent($0)) }
    }

    static func candidates(in directory: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        )) ?? []
        return entries.filter { url in
            guard url.lastPathComponent.wholeMatch(of: /Xe Computer( Dev)?( [0-9]+)?\.app/) != nil,
                  let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink == false
        }
    }

    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let userData = info["CrAppModeUserDataDir"] as? String, userData.hasPrefix("/"),
              let browserID = info["CrBundleIdentifier"] as? String,
              let source = info["CrAppModeShortcutURL"] as? String, let shortcut = URL(string: source),
              shortcut.scheme == "isolated-app", shortcut.host != nil else { return nil }
        self.url = url
        self.userData = userData
        self.browserID = browserID
        browserVersion = info["CFBundleVersion"] as? String
        self.shortcut = shortcut
    }

    func belongs(to profile: URL) -> Bool {
        BrowserProcessOwnership.normalizedPath(URL(fileURLWithPath: userData)) == BrowserProcessOwnership.normalizedPath(profile)
            || BrowserProcessOwnership.contains(userData, in: profile)
    }

    struct Search: Sendable {
        let applications: URL
        let browserID: String
        // A dev proxy's generated app ID does not identify its source URL.
        // Only a shim produced by this install can belong to the new source.
        private let existingDevCandidates: Set<URL>?

        init(applications: URL, browserID: String, development: Bool) {
            self.applications = applications
            self.browserID = browserID
            existingDevCandidates = development ? Set(BrowserShim.systemCandidates(in: applications)) : nil
        }

        func find(for profile: URL) -> URL? {
            let matches = BrowserShim.systemCandidates(in: applications).filter { url in
                guard let shim = BrowserShim(url), shim.browserID == browserID, shim.belongs(to: profile),
                      FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/_CodeSignature").path),
                      FileManager.default.isExecutableFile(atPath: url.appendingPathComponent("Contents/MacOS/app_mode_loader").path)
                else { return false }
                if let existingDevCandidates {
                    return !existingDevCandidates.contains(url) && shim.shortcut.host != trustedXeComputerWebBundleID
                }
                return shim.shortcut.host == trustedXeComputerWebBundleID
            }
            return matches.count == 1 ? matches[0] : nil
        }
    }
}
