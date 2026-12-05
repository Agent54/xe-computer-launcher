import Foundation
import Darwin
import SystemConfiguration

enum XeConnectPaths {
    static var executableURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/xe-connect") }
    /// Real state location; the socket paths below use the short ~/.xe/run alias.
    static var stateURL: URL { ExternalState.appDataURL.appendingPathComponent("xe-connect", isDirectory: true) }
    static var socketURL: URL { RuntimeSocketPaths.shared.xeConnectSocketURL }
    static var echoSocketURL: URL { RuntimeSocketPaths.shared.xeConnectEchoSocketURL }
}

enum XeConnectError: LocalizedError, Equatable {
    case executableMissing(String)
    case exited(Int32)
    case notReady
    case notRunning
    case invalidTicket
    case invalidService
    case agent(String)

    var errorDescription: String? {
        switch self {
        case .executableMissing(let path): "The bundled xe-connect helper is missing at \(path)."
        case .exited(let code): "xe-connect exited with code \(code). See System Logs."
        case .notReady: "xe-connect did not become ready. See System Logs."
        case .notRunning: "Xe Connect is not running."
        case .invalidTicket: "Paste a complete xe1: ticket from the other computer."
        case .invalidService: "Enter a service name such as hello or hello.app.localhost."
        case .agent(let message): message
        }
    }
}

struct XeConnectPeer: Sendable, Equatable {
    let endpointID: String
    let deviceName: String

    var shortID: String { endpointID.count > 14 ? "\(endpointID.prefix(8))…\(endpointID.suffix(6))" : endpointID }
}

struct XeConnectPeerStatus: Sendable, Equatable {
    let peer: XeConnectPeer
    /// "Direct", "Relay" or nil when no connection is open.
    let path: String?
    let rttMilliseconds: Double?

    var pathDescription: String {
        guard let path else { return "Idle" }
        guard let rttMilliseconds else { return path }
        return "\(path) · \(Int(rttMilliseconds.rounded())) ms"
    }
}

struct XeConnectInvitation: Sendable, Equatable {
    let ticket: String
    let expiresAt: Date
}

struct XeConnectEcho: Sendable, Equatable, Decodable {
    let deviceName: String
    let service: String

    enum CodingKeys: String, CodingKey {
        case deviceName = "device_name"
        case service
    }
}

struct XeConnectTestResult: Sendable, Equatable, Decodable {
    let hostname: String
    let provider: String
    let peerID: String?
    let status: Int
    let elapsedMilliseconds: Int
    let bodyPreview: String

    enum CodingKeys: String, CodingKey {
        case hostname, provider, status
        case peerID = "peer_id"
        case elapsedMilliseconds = "elapsed_ms"
        case bodyPreview = "body_preview"
    }

    var echo: XeConnectEcho? {
        try? JSONDecoder().decode(XeConnectEcho.self, from: Data(bodyPreview.utf8))
    }

    var summary: String {
        if let echo, status == 200 {
            return "Answered by \(echo.deviceName) for \(echo.service) in \(elapsedMilliseconds) ms"
        }
        if provider == "none" { return "No paired computer answered \(hostname)." }
        return "\(hostname) returned HTTP \(status) in \(elapsedMilliseconds) ms"
    }
}

/// Control API client for the agent's private Unix socket. Every call reads the
/// agent's control token from its owner-only state folder; it is never logged.
struct XeConnectClient: Sendable {
    let socketURL: URL
    let stateURL: URL

    static let serviceSuffix = ".app.localhost"

    func controlToken() throws -> String {
        let data = try Data(contentsOf: stateURL.appendingPathComponent("config.json"))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = object["control_token"] as? String, token.count >= 32 else {
            throw XeConnectError.notReady
        }
        return token
    }

    func selfPeer() async throws -> XeConnectPeer {
        try Self.decodePeer(await request("GET", "/_xe/self", timeout: .seconds(2)))
    }

    func invite(expiresIn seconds: Int = 600) async throws -> XeConnectInvitation {
        let raw = try await request("POST", "/_xe/invite", json: seconds)
        guard let object = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let expiresAt = (object["expires_at"] as? NSNumber)?.doubleValue else {
            throw XeConnectError.agent("xe-connect returned an invalid invitation.")
        }
        return XeConnectInvitation(ticket: Self.encodeTicket(raw), expiresAt: Date(timeIntervalSince1970: expiresAt))
    }

    func pair(ticket: String) async throws -> XeConnectPeer {
        let ticket = ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ticket.hasPrefix("xe1:"), ticket.count > 4, !ticket.contains(where: \.isWhitespace) else {
            throw XeConnectError.invalidTicket
        }
        return try Self.decodePeer(await request("POST", "/_xe/pair", json: ticket, timeout: .seconds(30)))
    }

    func unpair(endpointID: String) async throws {
        _ = try await request("POST", "/_xe/unpair", json: endpointID)
    }

    func peers() async throws -> [XeConnectPeerStatus] {
        try Self.peerStatuses(diagnostics: await request("GET", "/_xe/diagnostics", timeout: .seconds(5)))
    }

    func test(service input: String) async throws -> XeConnectTestResult {
        guard let hostname = Self.serviceHostname(input) else { throw XeConnectError.invalidService }
        let data = try await request("POST", "/_xe/test", json: ["hostname": hostname], timeout: .seconds(25))
        return try JSONDecoder().decode(XeConnectTestResult.self, from: data)
    }

    /// The admin UI is proxied by Workerd's Compose UI host to this agent's socket.
    func adminUIURL(httpPort: UInt16) throws -> URL {
        let port = httpPort == 80 ? "" : ":\(httpPort)"
        guard let url = URL(string: "http://compose-ui.localhost\(port)/_xe/ui/#token=\(try controlToken())") else {
            throw XeConnectError.notReady
        }
        return url
    }

    /// Accept `hello` or `hello.app.localhost` (any case, optional port); the
    /// result is the canonical name xe-connect routes on.
    static func serviceHostname(_ input: String) -> String? {
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let colon = name.lastIndex(of: ":"), name[name.index(after: colon)...].allSatisfy(\.isNumber) {
            name = String(name[..<colon])
        }
        let label = name.hasSuffix(serviceSuffix) ? String(name.dropLast(serviceSuffix.count)) : name
        guard let first = label.unicodeScalars.first, label.count <= 63,
              CharacterSet.alphanumerics.contains(first), first.isASCII,
              label.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") })
        else { return nil }
        return label + serviceSuffix
    }

    /// Identical to xe-connect's `Ticket::encode`: the invite response is the
    /// ticket's serde JSON, so its raw bytes are encoded without re-serializing.
    static func encodeTicket(_ raw: Data) -> String {
        "xe1:" + raw.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func peerStatuses(diagnostics data: Data) throws -> [XeConnectPeerStatus] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw XeConnectError.agent("xe-connect returned invalid diagnostics.")
        }
        let connections = (object["connections"] as? [[String: Any]] ?? []).filter { ($0["closed"] as? Bool) != true }
        return (object["peers"] as? [[String: Any]] ?? []).compactMap { entry in
            guard entry["paired"] as? Bool == true, let id = entry["peer_id"] as? String else { return nil }
            let name = (entry["profile"] as? [String: Any])?["device_name"] as? String
            let selected = connections
                .filter { $0["peer_id"] as? String == id }
                .flatMap { $0["paths"] as? [[String: Any]] ?? [] }
                .first { $0["selected"] as? Bool == true }
            let kind = selected?["kind"] as? String
            let path = kind.map { $0 == "relay" ? "Relay" : $0 == "direct_ip" ? "Direct" : $0.capitalized }
            let rtt = ((selected?["stats"] as? [String: Any])?["rtt_ms"] as? NSNumber)?.doubleValue
            return XeConnectPeerStatus(
                peer: XeConnectPeer(endpointID: id, deviceName: name?.isEmpty == false ? name! : "Unnamed computer"),
                path: path, rttMilliseconds: rtt
            )
        }
    }

    static func decodePeer(_ data: Data) throws -> XeConnectPeer {
        struct Peer: Decodable {
            struct Address: Decodable { let id: String }
            struct Profile: Decodable { let device_name: String }
            let address: Address
            let profile: Profile
        }
        let peer = try JSONDecoder().decode(Peer.self, from: data)
        return XeConnectPeer(endpointID: peer.address.id, deviceName: peer.profile.device_name)
    }

    private func request(_ method: String, _ path: String, json body: Any? = nil,
                         timeout: Duration = .seconds(10)) async throws -> Data {
        var headers = ["Authorization": "Bearer \(try controlToken())"]
        var data: Data?
        if let body {
            data = try JSONSerialization.data(withJSONObject: body, options: [.fragmentsAllowed])
            headers["Content-Type"] = "application/json"
        }
        let response: UnixSocketHTTP.Response
        do {
            response = try await UnixSocketHTTP.send(to: socketURL, method: method, path: path,
                                                     headers: headers, body: data, timeout: timeout)
        } catch UnixSocketHTTP.RequestError.unavailable {
            throw XeConnectError.notRunning
        }
        guard (200..<300).contains(response.status) else {
            let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
            throw XeConnectError.agent(object?["message"] as? String ?? "xe-connect returned HTTP \(response.status).")
        }
        return response.body
    }
}

/// Owns the xe-connect preview agent. It starts on demand from the hidden menu,
/// listens only on Unix sockets, and answers peers with the preview echo, so no
/// application is reachable through it.
@MainActor
final class XeConnectServer {
    enum State: Equatable {
        case stopped
        case starting
        case ready(XeConnectPeer)
        case failed(String)
    }

    let client: XeConnectClient
    private let executableURL: URL
    private let stateURL: URL
    private let socketURL: URL
    private let echoSocketURL: URL
    private let deviceName: @Sendable () -> String
    private let userName: String
    private let log: @MainActor @Sendable (String) -> Void
    private var process: Process?
    private var startTask: Task<XeConnectPeer, Error>?
    private var stopping = false
    private(set) var state: State = .stopped { didSet { if state != oldValue { onStateChange?() } } }
    var onStateChange: (() -> Void)?

    var isRunning: Bool { process?.isRunning == true }

    init(executableURL: URL = XeConnectPaths.executableURL, stateURL: URL = XeConnectPaths.stateURL,
         socketURL: URL = XeConnectPaths.socketURL, echoSocketURL: URL = XeConnectPaths.echoSocketURL,
         deviceName: @escaping @Sendable () -> String = XeConnectServer.computerName,
         userName: String = NSFullUserName(),
         log: @escaping @MainActor @Sendable (String) -> Void = { ExternalState.shared.appendLog("xe-connect", $0) }) {
        self.executableURL = executableURL
        self.stateURL = stateURL
        self.socketURL = socketURL
        self.echoSocketURL = echoSocketURL
        self.deviceName = deviceName
        self.userName = userName
        self.log = log
        client = XeConnectClient(socketURL: socketURL, stateURL: stateURL)
    }

    nonisolated static func computerName() -> String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?).flatMap { $0.isEmpty ? nil : $0 } ?? "Mac"
    }

    nonisolated static func arguments(stateURL: URL, socketURL: URL, echoSocketURL: URL,
                          deviceName: String, userName: String) -> [String] {
        var arguments = ["--state-dir", stateURL.path, "--device-name", deviceName]
        if !userName.isEmpty { arguments += ["--user-name", userName] }
        return arguments + [
            "--listen", "unix:\(socketURL.path)",
            "--upstream", "unix:\(echoSocketURL.path)",
            "serve", "--echo-upstream",
        ]
    }

    /// Start once; concurrent callers share the same startup.
    @discardableResult
    func start() async throws -> XeConnectPeer {
        if case .ready(let peer) = state, isRunning { return peer }
        if let startTask { return try await startTask.value }
        let task = Task { try await launch() }
        startTask = task
        defer { startTask = nil }
        do {
            let peer = try await task.value
            state = .ready(peer)
            return peer
        } catch {
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    private func launch() async throws -> XeConnectPeer {
        try Task.checkCancellation()
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw XeConnectError.executableMissing(executableURL.path)
        }
        for url in [socketURL, echoSocketURL] { try RuntimeSocketPaths.validateSocketPath(url) }
        try FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        state = .starting
        let child = Process()
        child.executableURL = executableURL
        child.arguments = Self.arguments(stateURL: stateURL, socketURL: socketURL, echoSocketURL: echoSocketURL,
                                         deviceName: deviceName(), userName: userName)
        child.currentDirectoryURL = stateURL
        // No inherited proxy, Rust logging or relay overrides.
        child.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        child.standardInput = FileHandle.nullDevice
        let output = Pipe()
        child.standardOutput = output
        child.standardError = output
        let log = self.log
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor in
                for line in text.split(whereSeparator: \.isNewline) { log(String(line)) }
            }
        }
        child.terminationHandler = { [weak self] child in
            output.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self, self.process === child else { return }
                self.process = nil
                if self.stopping {
                    self.state = .stopped
                } else {
                    log("xe-connect exited unexpectedly (code=\(child.terminationStatus)).")
                    self.state = .failed("xe-connect exited (code \(child.terminationStatus)). See System Logs.")
                }
            }
        }
        stopping = false
        do { try child.run() } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        process = child
        do {
            let deadline = ContinuousClock.now + .seconds(15)
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                guard child.isRunning else { throw XeConnectError.exited(child.terminationStatus) }
                if let peer = try? await client.selfPeer() {
                    log("Xe Connect preview ready as \(peer.deviceName) (\(peer.shortID)) at unix://\(socketURL.path)")
                    return peer
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw XeConnectError.notReady
        } catch {
            await stop()
            throw error
        }
    }

    func requestStop() {
        startTask?.cancel()
        guard let process, process.isRunning, !stopping else { return }
        stopping = true
        process.terminate()
    }

    func stop() async {
        guard let child = process else { state = .stopped; return }
        requestStop()
        let forced = await Task.detached {
            let deadline = ContinuousClock.now + .seconds(5)
            while child.isRunning && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let forced = child.isRunning
            if forced { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
            return forced
        }.value
        if forced {
            log("xe-connect did not exit after 5.0s; sent SIGKILL.")
            // A killed agent cannot remove its sockets; the next start replaces them.
        }
        if process === child { process = nil }
        state = .stopped
    }
}
