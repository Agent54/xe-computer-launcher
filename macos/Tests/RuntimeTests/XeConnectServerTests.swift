import Foundation
import Testing
@testable import macos

struct XeConnectServerTests {
    @Test func launchesOnlyOnUnixSocketsWithThePreviewEcho() {
        let arguments = XeConnectServer.arguments(
            stateURL: URL(fileURLWithPath: "/Users/me/Library/Application Support/dev.xe.computer/xe-connect"),
            socketURL: URL(fileURLWithPath: "/Users/me/.xe/run/xe-connect/agent.sock"),
            echoSocketURL: URL(fileURLWithPath: "/Users/me/.xe/run/xe-connect/echo.sock"),
            deviceName: "Jan's Mac", userName: "Jan"
        )
        #expect(arguments == [
            "--state-dir", "/Users/me/Library/Application Support/dev.xe.computer/xe-connect",
            "--device-name", "Jan's Mac", "--user-name", "Jan",
            "--listen", "unix:/Users/me/.xe/run/xe-connect/agent.sock",
            "--upstream", "unix:/Users/me/.xe/run/xe-connect/echo.sock",
            "serve", "--echo-upstream",
        ])
        #expect(!arguments.contains { $0.contains("127.0.0.1") || $0.hasPrefix("http") })
        let unnamed = XeConnectServer.arguments(
            stateURL: URL(fileURLWithPath: "/s"), socketURL: URL(fileURLWithPath: "/a.sock"),
            echoSocketURL: URL(fileURLWithPath: "/e.sock"), deviceName: "Mac", userName: ""
        )
        #expect(!unnamed.contains("--user-name"))
    }

    @Test func serviceNamesUseTheCanonicalAppHostWithoutRewriting() {
        #expect(XeConnectClient.serviceHostname("hello") == "hello.app.localhost")
        #expect(XeConnectClient.serviceHostname(" Notes.App.Localhost:5194 ") == "notes.app.localhost")
        #expect(XeConnectClient.serviceHostname("notes--nweb.app.localhost") == "notes--nweb.app.localhost")
        #expect(XeConnectClient.serviceHostname("stack_web-1") == "stack_web-1.app.localhost")
        for invalid in ["", "notes.localhost", "notes.web", "notes.app.localhost.", "-x", "no tes",
                        "nötes", String(repeating: "a", count: 64)] {
            #expect(XeConnectClient.serviceHostname(invalid) == nil, "\(invalid)")
        }
    }

    @Test func ticketsEncodeTheAgentsRawInvitationBytes() {
        // Bytes that exercise every base64url substitution and padding removal.
        let raw = Data([0xfb, 0xff, 0xbf, 0x7b, 0x22])
        #expect(XeConnectClient.encodeTicket(raw) == "xe1:-_-_eyI")
        let json = Data(#"{"version":1}"#.utf8)
        #expect(XeConnectClient.encodeTicket(json) == "xe1:eyJ2ZXJzaW9uIjoxfQ")
    }

    @Test func decodesPeersAndSelectedPathsFromDiagnostics() throws {
        let peer = try XeConnectClient.decodePeer(Data(#"""
            {"address":{"id":"abcdef0123456789abcdef","addrs":[{"Relay":"https://relay.example/"}]},
             "profile":{"device_name":"Jan's iMac","user_name":null}}
            """#.utf8))
        #expect(peer == XeConnectPeer(endpointID: "abcdef0123456789abcdef", deviceName: "Jan's iMac"))
        #expect(peer.shortID == "abcdef01…abcdef")

        let diagnostics = Data(#"""
            {"peers":[
              {"peer_id":"a","paired":true,"profile":{"device_name":"Direct Mac"}},
              {"peer_id":"b","paired":true,"profile":{"device_name":"Relay Mac"}},
              {"peer_id":"c","paired":true,"profile":null},
              {"peer_id":"d","paired":false,"profile":null}],
             "connections":[
              {"peer_id":"a","closed":false,"paths":[
                {"selected":false,"kind":"relay","stats":{"rtt_ms":80.0}},
                {"selected":true,"kind":"direct_ip","stats":{"rtt_ms":3.4}}]},
              {"peer_id":"b","closed":false,"paths":[{"selected":true,"kind":"relay","stats":{"rtt_ms":47.6}}]},
              {"peer_id":"c","closed":true,"paths":[{"selected":true,"kind":"relay","stats":{"rtt_ms":1}}]}]}
            """#.utf8)
        let statuses = try XeConnectClient.peerStatuses(diagnostics: diagnostics)
        #expect(statuses.map(\.peer.deviceName) == ["Direct Mac", "Relay Mac", "Unnamed computer"])
        #expect(statuses.map(\.pathDescription) == ["Direct · 3 ms", "Relay · 48 ms", "Idle"])
    }

    @Test func summarizesEchoAnswers() throws {
        let result = try JSONDecoder().decode(XeConnectTestResult.self, from: Data(#"""
            {"hostname":"hello.app.localhost","provider":"peer","peer_id":"b","status":200,"elapsed_ms":42,
             "body_preview":"{\"device_name\":\"Jan's iMac\",\"service\":\"hello.app.localhost\"}","truncated":false}
            """#.utf8))
        #expect(result.echo == XeConnectEcho(deviceName: "Jan's iMac", service: "hello.app.localhost"))
        #expect(result.summary == "Answered by Jan's iMac for hello.app.localhost in 42 ms")
        let missing = try JSONDecoder().decode(XeConnectTestResult.self, from: Data(#"""
            {"hostname":"hello.app.localhost","provider":"none","peer_id":null,"status":404,"elapsed_ms":3,
             "body_preview":"No paired computer offers this hostname.","truncated":false}
            """#.utf8))
        #expect(missing.summary == "No paired computer answered hello.app.localhost.")
    }

    @Test func adminUIUsesTheComposeUIHostAndReadsTheTokenPrivately() throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("xe-connect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let client = XeConnectClient(socketURL: state.appendingPathComponent("agent.sock"), stateURL: state)
        #expect(throws: (any Error).self) { try client.adminUIURL(httpPort: 80) }
        let token = String(repeating: "t", count: 43)
        try Data(#"{"control_token":"\#(token)"}"#.utf8).write(to: state.appendingPathComponent("config.json"))
        #expect(try client.adminUIURL(httpPort: 80).absoluteString == "http://compose-ui.localhost/_xe/ui/#token=\(token)")
        #expect(try client.adminUIURL(httpPort: 5196).absoluteString == "http://compose-ui.localhost:5196/_xe/ui/#token=\(token)")
    }

    @Test func reportsAStoppedAgentWithoutExposingTheToken() async throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("xe-connect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        try Data(#"{"control_token":"\#(String(repeating: "s", count: 43))"}"#.utf8)
            .write(to: state.appendingPathComponent("config.json"))
        let client = XeConnectClient(socketURL: URL(fileURLWithPath: "/tmp/xe-missing-\(UUID().uuidString.prefix(8)).sock"),
                                     stateURL: state)
        await #expect(throws: XeConnectError.notRunning) { _ = try await client.selfPeer() }
        await #expect(throws: XeConnectError.invalidTicket) { _ = try await client.pair(ticket: "not a ticket") }
        await #expect(throws: XeConnectError.invalidService) { _ = try await client.test(service: "notes.localhost") }
    }

    /// Opt-in end-to-end check against a real binary:
    /// XE_CONNECT_BINARY=/path/to/xe-connect make -C macos BUILD_CONFIG=debug test
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XE_CONNECT_BINARY"] != nil))
    @MainActor func startsAndStopsARealAgent() async throws {
        let binary = URL(fileURLWithPath: ProcessInfo.processInfo.environment["XE_CONNECT_BINARY"]!)
        let root = URL(fileURLWithPath: "/tmp/xec-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = XeConnectServer(
            executableURL: binary, stateURL: root,
            socketURL: root.appendingPathComponent("agent.sock"),
            echoSocketURL: root.appendingPathComponent("echo.sock"),
            deviceName: { "Test Mac" }, userName: "Tester", log: { _ in }
        )
        let peer = try await server.start()
        #expect(peer.deviceName == "Test Mac")
        #expect(try await server.start() == peer)
        let invitation = try await server.client.invite()
        #expect(invitation.ticket.hasPrefix("xe1:"))
        #expect(try await server.client.peers().isEmpty)
        let result = try await server.client.test(service: "hello")
        #expect(result.provider == "none")
        await server.stop()
        #expect(!server.isRunning)
        #expect(server.state == .stopped)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("agent.sock").path))
    }
}
