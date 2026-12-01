import AppKit
import Testing
@testable import macos

@MainActor
struct LogPanelControllerTests {
    @Test func firstPaintContainsTheFilteredTailWithoutWaitingForTheJournal() throws {
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/log-panel-tests/\(UUID().uuidString)")
        let store = SystemLogStore(directoryURL: directory, configuration: .init(flushDelay: 60))
        for index in 1...2_000 {
            store.append("runtime", "Info: completed work \(index)")
            store.append("runtime", "Warning: retry needed \(index)")
        }

        let panel = LogPanelController(logStore: store)
        let window = try #require(panel.window)
        window.contentView?.layoutSubtreeIfNeeded()
        defer { panel.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window)) }
        panel.prepareContents(showingIssues: true)

        let scrollView = try #require(window.contentView?.subviews.compactMap { $0 as? NSScrollView }.first)
        let textView = try #require(scrollView.documentView as? NSTextView)
        #expect(textView.string.contains("Warning: retry needed 2000"))
        #expect(!textView.string.contains("Info: completed work"))
        #expect(textView.string.split(separator: "\n").count == 160)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func clearButtonAndCommandKClearDisplayedLogsWithoutDeletingHistory() async throws {
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/log-panel-tests/\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SystemLogStore(directoryURL: directory, configuration: .init(flushDelay: 60))
        store.append("runtime", "Before clear runtime line")
        store.append("compose", "Error: before clear compose failure")

        let panel = LogPanelController(logStore: store)
        let window = try #require(panel.window)
        window.contentView?.layoutSubtreeIfNeeded()
        defer { panel.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window)) }
        panel.prepareContents(showingIssues: false)

        let subviews = try #require(window.contentView?.subviews)
        let scrollView = try #require(subviews.compactMap { $0 as? NSScrollView }.first)
        let textView = try #require(scrollView.documentView as? NSTextView)
        let buttons = subviews.compactMap { $0 as? NSButton }
        let clearButton = try #require(buttons.first { $0.title == "Clear" })
        let earlierButton = try #require(buttons.first { $0.title == "Load earlier" })
        let segmentedControl = try #require(subviews.compactMap { $0 as? NSSegmentedControl }.first)

        #expect(clearButton.keyEquivalent == "k")
        #expect(clearButton.keyEquivalentModifierMask == [.command])
        #expect(textView.string.contains("Before clear runtime line"))

        // Trigger Clear via Cmd+K while textView is first responder.
        window.makeFirstResponder(textView)
        let cmdK = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "k",
            charactersIgnoringModifiers: "k",
            isARepeat: false,
            keyCode: 40
        ))
        #expect(window.performKeyEquivalent(with: cmdK))
        #expect(textView.string.isEmpty)
        #expect(earlierButton.isEnabled)

        // Switching tabs stays empty for pre-clear entries, while new logs appear.
        store.append("runtime", "After clear runtime line")
        segmentedControl.selectedSegment = 2 // Runtime
        _ = segmentedControl.sendAction(segmentedControl.action, to: segmentedControl.target)
        #expect(!textView.string.contains("Before clear runtime line"))
        #expect(textView.string.contains("After clear runtime line"))

        // Clicking Clear directly empties again.
        clearButton.performClick(nil)
        #expect(textView.string.isEmpty)

        // Opening via Issues Detected resets the clear floor so existing errors remain reachable.
        #expect(panel.prepareContents(showingIssues: true))
        #expect(textView.string.contains("before clear compose failure"))
        #expect(store.snapshot().entries.count == 3)
    }
}
