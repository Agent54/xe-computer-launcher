import Foundation
import LauncherMaintenance
import Testing
@testable import macos

struct BrowserProfileArchiveTests {
    private let fm = FileManager.default
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/profile-tests/\(UUID().uuidString)")
    private var applications: URL { root.appendingPathComponent("Applications") }
    private var system: URL { applications.appendingPathComponent("Chromium Apps.localized") }

    private func profile(_ name: String) throws -> URL {
        let folder = root.appendingPathComponent("profiles/\(name)", isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("Default"), withIntermediateDirectories: true)
        try Data(name.utf8).write(to: folder.appendingPathComponent("Local State"))
        return folder
    }

    private func shim(_ name: String, profile: URL, directory: URL? = nil,
                      id: String = trustedXeComputerWebBundleID, browser: String = "net.imput.helium") throws -> URL {
        let url = (directory ?? system).appendingPathComponent(name, isDirectory: true)
        let contents = url.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents.appendingPathComponent("_CodeSignature"), withIntermediateDirectories: true)
        try fm.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let loader = contents.appendingPathComponent("MacOS/app_mode_loader")
        try Data().write(to: loader)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: loader.path)
        let plist = ["CrAppModeUserDataDir": profile.appendingPathComponent("-/Web Applications/_crx_example").path,
                     "CrBundleIdentifier": browser, "CFBundleVersion": "0.21.2.1",
                     "CrAppModeShortcutURL": "isolated-app://\(id)/"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return url
    }

    @Test func numberedShimRequiresMatchingProfileEngineAndApp() throws {
        defer { try? fm.removeItem(at: root) }
        let dev = try profile("dev")
        _ = try shim("Xe Computer.app", profile: profile("dev-other"))
        _ = try shim("Xe Computer 1.app", profile: dev, browser: "com.google.Chrome")
        _ = try shim("Xe Computer 2.app", profile: dev, id: "other-app")
        _ = try shim("Xe Computer backup.app", profile: dev)
        let search = BrowserShim.Search(applications: applications, browserID: "net.imput.helium", development: false)
        #expect(search.find(for: dev) == nil)
        let numbered = try shim("Xe Computer 12.app", profile: dev)
        #expect(search.find(for: dev) == numbered)
        _ = try shim("Xe Computer 13.app", profile: dev)
        #expect(search.find(for: dev) == nil)
    }

    @Test func devInstallIgnoresOldSourcesAndReleaseShims() throws {
        defer { try? fm.removeItem(at: root) }
        let shared = try profile("default")
        _ = try shim("Xe Computer.app", profile: shared, id: "previous")
        let search = BrowserShim.Search(applications: applications, browserID: "net.imput.helium", development: true)
        _ = try shim("Xe Computer 1.app", profile: shared)
        #expect(search.find(for: shared) == nil)
        let current = try shim("Xe Computer 2.app", profile: shared, id: "new")
        #expect(search.find(for: shared) == current)
    }

    @Test func archiveMovesOnlyListedProfilesAndRecordsMatchingShims() throws {
        defer { try? fm.removeItem(at: root) }
        let data = try AnchoredDirectory(root, create: true)
        let kept = ["default", "stable", "beta", "canary", "selected"]
        for name in kept { _ = try profile(name) }
        let dev = try profile("dev")
        _ = try profile("old backup")
        try fm.createSymbolicLink(at: root.appendingPathComponent("profiles/link"), withDestinationURL: dev)
        try fm.createDirectory(at: root.appendingPathComponent("profiles/unrelated/Default"), withIntermediateDirectories: true)
        let unrelated = try shim("Xe Computer.app", profile: root.appendingPathComponent("profiles/default"))
        let numbered = try shim("Xe Computer 1.app", profile: dev)
        let managed = try shim("Xe Computer Dev.app", profile: dev, directory: root.appendingPathComponent("shims/dev"), id: "dev-source")
        let plan = try #require(try BrowserProfileArchive(data: data, selectedProfile: "selected"))
        #expect(plan.names == ["dev", "old backup"])
        let late = try profile("later")
        let archive = try plan.archive(applications: applications)
        #expect(archive.deletingLastPathComponent().lastPathComponent == "archive")
        for name in plan.names {
            #expect(!fm.fileExists(atPath: root.appendingPathComponent("profiles/\(name)").path))
            #expect(try Data(contentsOf: archive.appendingPathComponent("profiles/\(name)/Local State")) == Data(name.utf8))
        }
        for name in kept { #expect(fm.fileExists(atPath: root.appendingPathComponent("profiles/\(name)/Local State").path)) }
        for url in [numbered, managed, unrelated, late] { #expect(fm.fileExists(atPath: url.path)) }
        let notes = try String(contentsOf: archive.appendingPathComponent("README.txt"), encoding: .utf8)
        for path in [numbered.path, managed.path, dev.path, "helium/0.21.2.1/Helium.app/Contents/MacOS/Helium"] {
            #expect(notes.contains(path))
        }
        #expect(!notes.contains(unrelated.path))
        #expect(try BrowserProfileArchive(data: data, selectedProfile: "selected")?.names == ["later"])
    }

    @Test func changedProfileCannotBeArchivedUnderEarlierApproval() throws {
        defer { try? fm.removeItem(at: root) }
        let original = try profile("dev")
        let data = try AnchoredDirectory(root)
        let plan = try #require(try BrowserProfileArchive(data: data, selectedProfile: "default"))
        try fm.moveItem(at: original, to: root.appendingPathComponent("elsewhere"))
        let replacement = try profile("dev")
        #expect(throws: (any Error).self) { try plan.archive(applications: applications) }
        #expect(fm.fileExists(atPath: replacement.path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("archive").path))
    }

    @Test func existingSharedProfilesDoNotPromptAndMissingShimsLeaveARecord() throws {
        defer { try? fm.removeItem(at: root) }
        _ = try profile("default")
        let data = try AnchoredDirectory(root)
        #expect(try BrowserProfileArchive(data: data, selectedProfile: "default") == nil)
        let old = try profile("old")
        try Data(#"{"app_shims":{"original-shim":{}},"other":"private"}"#.utf8)
            .write(to: old.appendingPathComponent("Local State"))
        try Data("157.0.0.1".utf8).write(to: old.appendingPathComponent("Last Version"))
        let plan = try #require(try BrowserProfileArchive(data: data, selectedProfile: "default"))
        let archive = try plan.archive(applications: applications)
        let notes = try String(contentsOf: archive.appendingPathComponent("README.txt"), encoding: .utf8)
        #expect(notes.contains("original-shim"))
        #expect(notes.contains("157.0.0.1"))
        #expect(notes.contains("No matching Xe Computer shim"))
        #expect(!notes.contains("\"other\""))
        #expect(try BrowserProfileArchive(data: data, selectedProfile: "default") == nil)
    }

    @Test func redirectedArchiveCannotMoveProfilesOutsideAppData() throws {
        defer { try? fm.removeItem(at: root) }
        let dev = try profile("dev")
        let data = try AnchoredDirectory(root)
        let plan = try #require(try BrowserProfileArchive(data: data, selectedProfile: "default"))
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("archive"), withDestinationURL: other)
        #expect(throws: (any Error).self) { try plan.archive(applications: applications) }
        #expect(try fm.contentsOfDirectory(atPath: other.path).isEmpty)
        #expect(fm.fileExists(atPath: dev.path))
    }
}
