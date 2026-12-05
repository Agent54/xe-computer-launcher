import AppKit

/// Hidden-menu test panel for the Xe Connect preview: generate a pairing ticket or
/// join one from another computer, then send a test request to a paired computer.
@MainActor
final class XeConnectPanelController: NSWindowController, NSWindowDelegate {
    private let server: XeConnectServer
    private let adminHTTPPort: @MainActor () -> UInt16

    private let statusLabel = NSTextField(labelWithString: "Xe Connect is stopped.")
    private let spinner = NSProgressIndicator()
    private let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private let modeControl = NSSegmentedControl(labels: ["Generate Ticket", "Join Remote"], trackingMode: .selectOne,
                                                 target: nil, action: nil)
    private let generateView = NSStackView()
    private let joinView = NSStackView()
    private let generateButton = NSButton(title: "Generate Ticket", target: nil, action: nil)
    private let ticketView = XeConnectPanelController.textView(editable: false)
    private let copyButton = NSButton(title: "Copy Ticket", target: nil, action: nil)
    private let expiryLabel = NSTextField(labelWithString: "")
    private let remoteTicketView = XeConnectPanelController.textView(editable: true)
    private let joinButton = NSButton(title: "Join", target: nil, action: nil)
    private let joinResultLabel = NSTextField(wrappingLabelWithString: "")
    private let serviceField = NSTextField()
    private let sendButton = NSButton(title: "Send", target: nil, action: nil)
    private let testResultLabel = NSTextField(wrappingLabelWithString: "")
    private let peersStack = NSStackView()
    private let adminButton = NSButton(title: "Open Admin UI…", target: nil, action: nil)
    private var busy = false { didSet { render() } }
    private var peers: [XeConnectPeerStatus] = []
    private var refreshTask: Task<Void, Never>?
    private var invitation: XeConnectInvitation?

    init(server: XeConnectServer, adminHTTPPort: @escaping @MainActor () -> UInt16) {
        self.server = server
        self.adminHTTPPort = adminHTTPPort
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Xe Connect (Preview)"
        window.minSize = NSSize(width: 480, height: 520)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        super.init(window: window)
        window.delegate = self
        setupContent()
        server.onStateChange = { [weak self] in self?.render() }
        render()
    }

    required init?(coder: NSCoder) { nil }

    func present() {
        if let window, !window.isVisible, let screen = NSScreen.main {
            let frame = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2))
        }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        startAgent()
        startRefreshing()
    }

    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        refreshTask = nil
    }

    // MARK: Actions

    @objc private func retry() { startAgent() }

    @objc private func modeChanged() { render() }

    @objc private func generate() {
        run { [self] in
            let invitation = try await server.client.invite()
            self.invitation = invitation
            ticketView.string = invitation.ticket
            let time = DateFormatter.localizedString(from: invitation.expiresAt, dateStyle: .none, timeStyle: .short)
            expiryLabel.stringValue = "One computer can join with this ticket until \(time)."
        }
    }

    @objc private func copyTicket() {
        guard let ticket = invitation?.ticket else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ticket, forType: .string)
        expiryLabel.stringValue = "Copied. " + expiryLabel.stringValue.replacingOccurrences(of: "Copied. ", with: "")
    }

    @objc private func join() {
        let ticket = remoteTicketView.string
        joinResultLabel.stringValue = "Joining…"
        run(onError: { [weak self] in self?.joinResultLabel.stringValue = $0 }) { [self] in
            let peer = try await server.client.pair(ticket: ticket)
            remoteTicketView.string = ""
            joinResultLabel.stringValue = "Connected to \(peer.deviceName)."
            await refreshPeers()
        }
    }

    @objc private func sendTest() {
        let service = serviceField.stringValue.isEmpty ? "hello" : serviceField.stringValue
        testResultLabel.stringValue = "Sending…"
        run(onError: { [weak self] in self?.testResultLabel.stringValue = $0 }) { [self] in
            let result = try await server.client.test(service: service)
            testResultLabel.stringValue = result.summary
            await refreshPeers()
        }
    }

    @objc private func unpair(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        run { [self] in
            try await server.client.unpair(endpointID: id)
            await refreshPeers()
        }
    }

    @objc private func openAdminUI() {
        run { [self] in
            try await server.start()
            NSWorkspace.shared.open(try server.client.adminUIURL(httpPort: adminHTTPPort()))
        }
    }

    // MARK: State

    private func startAgent() {
        Task { [weak self] in
            guard let self else { return }
            _ = try? await server.start()
            await refreshPeers()
        }
    }

    private func startRefreshing() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                await self.refreshPeers()
            }
        }
    }

    private func refreshPeers() async {
        guard case .ready = server.state, server.isRunning else { return }
        guard let peers = try? await server.client.peers() else { return }
        self.peers = peers
        renderPeers()
    }

    private func run(onError: ((String) -> Void)? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task { [weak self] in
            do { try await action() } catch {
                if let onError { onError(error.localizedDescription) } else { self?.showError(error) }
            }
            self?.busy = false
        }
    }

    private func showError(_ error: Error) {
        guard let window else { return }
        let alert = NSAlert(error: error)
        alert.beginSheetModal(for: window)
    }

    private func render() {
        let ready: Bool
        switch server.state {
        case .stopped:
            statusLabel.stringValue = "Xe Connect is stopped."
            ready = false
        case .starting:
            statusLabel.stringValue = "Starting Xe Connect…"
            ready = false
        case .ready(let peer):
            statusLabel.stringValue = "Ready as \(peer.deviceName) (\(peer.shortID))"
            ready = true
        case .failed(let message):
            statusLabel.stringValue = message
            ready = false
        }
        if server.state == .starting || busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        retryButton.isHidden = !(server.state == .stopped || { if case .failed = server.state { return true }; return false }())
        let joining = modeControl.selectedSegment == 1
        generateView.isHidden = joining
        joinView.isHidden = !joining
        for control in [generateButton, joinButton, sendButton, adminButton] as [NSControl] {
            control.isEnabled = ready && !busy
        }
        copyButton.isEnabled = invitation != nil
        renderPeers()
    }

    private func renderPeers() {
        peersStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !peers.isEmpty else {
            peersStack.addArrangedSubview(Self.secondaryLabel("No paired computers yet."))
            return
        }
        for status in peers {
            let label = NSTextField(labelWithString: "\(status.peer.deviceName) — \(status.peer.shortID) — \(status.pathDescription)")
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let button = NSButton(title: "Unpair", target: self, action: #selector(unpair(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(status.peer.endpointID)
            button.controlSize = .small
            button.isEnabled = !busy
            peersStack.addArrangedSubview(NSStackView(views: [label, button]))
        }
    }

    // MARK: Layout

    private func setupContent() {
        guard let contentView = window?.contentView else { return }
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        retryButton.target = self
        retryButton.action = #selector(retry)
        retryButton.controlSize = .small
        statusLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [spinner, statusLabel, retryButton])

        let notice = Self.secondaryLabel(
            "Preview: paired computers only see each other's device name and the service names they ask for. No apps are shared."
        )

        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.selectedSegment = 0

        generateButton.target = self
        generateButton.action = #selector(generate)
        copyButton.target = self
        copyButton.action = #selector(copyTicket)
        expiryLabel.textColor = .secondaryLabelColor
        generateView.orientation = .vertical
        generateView.alignment = .leading
        generateView.addArrangedSubview(generateButton)
        let ticketScroll = Self.scroll(ticketView)
        generateView.addArrangedSubview(ticketScroll)
        generateView.addArrangedSubview(NSStackView(views: [copyButton, expiryLabel]))

        joinButton.target = self
        joinButton.action = #selector(join)
        joinView.orientation = .vertical
        joinView.alignment = .leading
        joinView.addArrangedSubview(Self.secondaryLabel("Paste the xe1: ticket generated on the other computer."))
        let remoteScroll = Self.scroll(remoteTicketView)
        joinView.addArrangedSubview(remoteScroll)
        joinView.addArrangedSubview(NSStackView(views: [joinButton, joinResultLabel]))

        serviceField.placeholderString = "hello (sent as hello.app.localhost)"
        serviceField.target = self
        serviceField.action = #selector(sendTest)
        sendButton.target = self
        sendButton.action = #selector(sendTest)
        let testRow = NSStackView(views: [serviceField, sendButton])

        peersStack.orientation = .vertical
        peersStack.alignment = .leading

        adminButton.target = self
        adminButton.action = #selector(openAdminUI)
        adminButton.toolTip = "Opens the xe-connect admin UI through compose-ui.localhost/_xe/ui/."
        let closeButton = NSButton(title: "Close", target: window, action: #selector(NSWindow.performClose(_:)))
        closeButton.keyEquivalent = "\u{1b}"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [adminButton, spacer, closeButton])

        let stack = NSStackView(views: [
            header, notice, modeControl, generateView, joinView,
            Self.separator(), Self.sectionLabel("Test a Paired Computer"), testRow, testResultLabel,
            Self.separator(), Self.sectionLabel("Paired Computers"), peersStack,
            footer,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        var constraints = [
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor),
            ticketScroll.heightAnchor.constraint(equalToConstant: 90),
            remoteScroll.heightAnchor.constraint(equalToConstant: 90),
        ]
        for view in [header, notice, generateView, joinView, testRow, testResultLabel, peersStack, footer] {
            constraints.append(view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32))
        }
        constraints.append(ticketScroll.widthAnchor.constraint(equalTo: generateView.widthAnchor))
        constraints.append(remoteScroll.widthAnchor.constraint(equalTo: joinView.widthAnchor))
        NSLayoutConstraint.activate(constraints)
    }

    private static func textView(editable: Bool) -> NSTextView {
        let view = NSTextView()
        view.isEditable = editable
        view.isSelectable = true
        view.isRichText = false
        view.allowsUndo = editable
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        view.textContainerInset = NSSize(width: 4, height: 4)
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.autoresizingMask = [.width]
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        return view
    }

    private static func scroll(_ textView: NSTextView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = textView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    private static func secondaryLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return label
    }

    private static func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
        return label
    }

    private static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }
}
