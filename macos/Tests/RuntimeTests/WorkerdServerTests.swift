import Foundation
import Darwin
import Synchronization
import Testing
@testable import macos

@Suite(.serialized)
@MainActor
struct WorkerdServerTests {
    @MainActor private final class LogCollector { var lines: [String] = [] }
    private let macosRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var devtoolsAssets: URL { macosRoot.appendingPathComponent(".build/workerd/resources/devtools") }

    private func verifiedMacosRoot() throws -> URL {
        let fm = FileManager.default
        try #require(macosRoot.lastPathComponent == "macos", "Expected macos package root: \(macosRoot.path)")
        try #require(fm.fileExists(atPath: macosRoot.appendingPathComponent("Package.swift").path))
        try #require(fm.fileExists(atPath: macosRoot.appendingPathComponent("Makefile").path))
        try #require(fm.fileExists(atPath: macosRoot.appendingPathComponent("Sources/macos").path))
        return macosRoot
    }

    private func makeSafeTempDir(name: String) throws -> URL {
        let parent = URL(fileURLWithPath: "/tmp/xe-test-tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let dir = parent.appendingPathComponent("xe-test-\(name)-\(UUID().uuidString.prefix(8)).xe-test-tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data("\(name)\n".utf8).write(to: dir.appendingPathComponent(".xe-test-temp-dir"), options: .atomic)
        return dir
    }

    private func removeSafeTempDir(_ dir: URL, name: String) {
        let expectedParent = "/tmp/xe-test-tmp"
        guard dir.deletingLastPathComponent().path == expectedParent,
              dir.lastPathComponent.hasPrefix("xe-test-\(name)-"),
              dir.lastPathComponent.hasSuffix(".xe-test-tmp") else { return }
        let sentinel = dir.appendingPathComponent(".xe-test-temp-dir")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: sentinel.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let content = try? String(contentsOf: sentinel, encoding: .utf8),
              content == "\(name)\n" else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func orphanCleanupOnlySelectsThisAccountsXeWorkerd() {
        let stateURL = URL(fileURLWithPath: "/Users/test/Library/Application Support/dev.xe.computer/workerd")
        let command = "/Applications/Xe Launcher.app/Contents/Helpers/workerd serve --experimental " +
            stateURL.appendingPathComponent("ui-https/config.capnp").path +
            " --socket-addr management=127.0.0.1:8094 --socket-fd ingest=3"
        func matches(_ parentPID: pid_t = 1, _ uid: uid_t = 501, _ args: String = command,
                     _ directory: URL = stateURL) -> Bool {
            WorkerdOrphanCleanup.matchesOwnedOrphan(parentPID: parentPID, uid: uid,
                                                    commandAndArguments: args, stateURL: directory,
                                                    currentUID: 501)
        }
        #expect(matches())
        #expect(!matches(42))
        #expect(!matches(1, 502))
        #expect(!matches(1, 501, command.replacingOccurrences(of: "/Contents/Helpers/workerd", with: "/Other/workerd")))
        #expect(!matches(1, 501, command.replacingOccurrences(of: "management=127.0.0.1:8094", with: "management=127.0.0.1:8095")))
        #expect(!matches(1, 501, command, stateURL.appendingPathComponent("another-app")))
        let psOutput = """
           77     1   501 \(command)
           78    77   501 \(command)
           79     1   502 \(command)
           80     1   501 /usr/local/bin/workerd serve --experimental \(stateURL.path)/ui-https/config.capnp --socket-addr management=127.0.0.1:8094
           """
        #expect(WorkerdOrphanCleanup.candidatePIDs(in: psOutput, stateURL: stateURL, currentUID: 501) == [77])
    }

    @Test func hostLifecycleWithoutVM() async throws {
        let macosRoot = try verifiedMacosRoot()
        let root = try makeSafeTempDir(name: "workerd")
        defer { removeSafeTempDir(root, name: "workerd") }
        let binary = macosRoot.appendingPathComponent(".build/workerd/workerd")
        let composeBinary = macosRoot.appendingPathComponent(".build/compose-server/docker-compose")
        try #require(FileManager.default.isExecutableFile(atPath: binary.path), "Run make workerd before runtime tests")
        try #require(FileManager.default.isExecutableFile(atPath: composeBinary.path), "Run make compose-server before runtime tests")
        let config = macosRoot.deletingLastPathComponent().appendingPathComponent("workerd/config.capnp")
        let managementPort = try freePort()
        var routingPort = try freePort()
        while routingPort == managementPort { routingPort = try freePort() }
        var tlsPort = try freePort()
        while tlsPort == managementPort || tlsPort == routingPort { tlsPort = try freePort() }
        let runtimeStatus = root.appendingPathComponent("runtime-status", isDirectory: true)
        let maintenanceSocket = root.appendingPathComponent("maintenance.sock")
        let cleanupRuns = Mutex(0)
        let maintenance = ContainerMaintenanceServer(socketURL: maintenanceSocket) { run in
            if run { cleanupRuns.withLock { $0 += 1 } }
            return ContainerMaintenanceServer.Reply(
                status: run ? 202 : 200,
                body: Data("{\"running\":\(run),\"completedAt\":\"2026-10-04T06:05:19Z\",\"results\":[]}".utf8)
            )
        }
        try maintenance.start()
        defer { maintenance.stop() }
        let composeSocket = root.appendingPathComponent("compose.sock")
        let composeGatewaySocket = root.appendingPathComponent("compose-gateway.sock")
        let compose = ComposeServer(
            executableURL: composeBinary,
            stacksURL: root.appendingPathComponent("stacks", isDirectory: true),
            socketURL: composeSocket,
            gatewaySocketURL: composeGatewaySocket,
            relaySocketURL: root.appendingPathComponent("missing-relay.sock"),
            prepareBuilder: { _ in [:] },
            log: { _ in }
        )
        try await compose.start(dockerSocketURL: root.appendingPathComponent("missing-docker.sock"))
        let logs = LogCollector()
        let server = WorkerdServer(executableURL: binary, configURL: config,
                                  stateURL: root,
                                  devtoolsURL: devtoolsAssets,
                                  runtimeStatusURL: runtimeStatus,
                                  maintenanceSocketURL: maintenanceSocket,
                                  dockerSocketURL: root.appendingPathComponent("missing-docker.sock"),
                                  managementPort: managementPort, routingPort: routingPort,
                                  tlsPort: tlsPort, log: { logs.lines.append($0) })
        do { try await server.start(composeSocketURL: composeSocket, composeGatewaySocketURL: composeGatewaySocket) }
        catch {
            await compose.stop()
            Issue.record("workerd startup: \(error); logs: \(logs.lines.joined(separator: " | "))")
            throw error
        }
        do {
            #expect(server.isRunning)
            let second = WorkerdServer(executableURL: binary, configURL: config,
                                       stateURL: root, devtoolsURL: devtoolsAssets,
                                       runtimeStatusURL: runtimeStatus, log: { _ in })
            await #expect(throws: WorkerdError.self) {
                try await second.start(composeSocketURL: composeSocket, composeGatewaySocketURL: composeGatewaySocket)
            }
            await second.stop()
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: server.uiURL)
            request.setValue("127.0.0.1:8094", forHTTPHeaderField: "Host")
            let (html, response) = try await session.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(!html.isEmpty)
            #expect(String(decoding: html, as: UTF8.self).contains("<!doctype html>") || String(decoding: html, as: UTF8.self).contains("<html"))
            try Data(#"{"phase":"healthy","message":"Ready"}"#.utf8)
                .write(to: runtimeStatus.appendingPathComponent("status.json"))
            // Initialize disk tracking before cleanup, even with Docker unavailable.
            var inventoryRequest = URLRequest(url: server.uiURL.appendingPathComponent("v1.24/disk-usage"))
            inventoryRequest.setValue("127.0.0.1:8094", forHTTPHeaderField: "Host")
            let (_, inventoryResponse) = try await session.data(for: inventoryRequest)
            #expect((inventoryResponse as? HTTPURLResponse)?.statusCode == 503)
            var cleanupRequest = URLRequest(url: server.uiURL.appendingPathComponent("v1.24/disk-usage/cleanup"))
            cleanupRequest.setValue("127.0.0.1:8094", forHTTPHeaderField: "Host")
            let (statusBody, statusResponse) = try await session.data(for: cleanupRequest)
            #expect((statusResponse as? HTTPURLResponse)?.statusCode == 200,
                    "cleanup status: \(String(decoding: statusBody, as: UTF8.self)); logs: \(logs.lines.joined(separator: " | "))")
            #expect(cleanupRuns.withLock { $0 } == 0)
            cleanupRequest.httpMethod = "POST"
            let (cleanupBody, cleanupResponse) = try await session.data(for: cleanupRequest)
            #expect((cleanupResponse as? HTTPURLResponse)?.statusCode == 202,
                    "cleanup trigger: \(String(decoding: cleanupBody, as: UTF8.self)); logs: \(logs.lines.joined(separator: " | "))")
            #expect(cleanupRuns.withLock { $0 } == 1)
            var publicHTTP = URLRequest(url: URL(string: "http://127.0.0.1:\(routingPort)/")!)
            publicHTTP.setValue("compose-ui.localhost:\(routingPort)", forHTTPHeaderField: "Host")
            let (publicHTML, publicResponse) = try await session.data(for: publicHTTP)
            #expect((publicResponse as? HTTPURLResponse)?.statusCode == 200)
            #expect(publicHTML == html)
            let httpsURL = "https://compose-ui.localhost:\(tlsPort)/"
            let rootCertificate = root.appendingPathComponent("ui-https/root.crt")
            let wildcard = Process()
            wildcard.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            wildcard.arguments = ["--disable", "--silent", "--show-error", "--cacert", rootCertificate.path,
                                  "--noproxy", "*", "--resolve", "web_demo.app.localhost:\(tlsPort):127.0.0.1",
                                  "--output", "/dev/null", "--write-out", "%{http_code}",
                                  "https://web_demo.app.localhost:\(tlsPort)/"]
            let wildcardOutput = Pipe()
            wildcard.standardOutput = wildcardOutput
            wildcard.standardError = wildcardOutput
            try wildcard.run()
            wildcard.waitUntilExit()
            let wildcardResult = String(decoding: wildcardOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let cert = Process()
            cert.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            cert.arguments = ["x509", "-noout", "-text", "-in",
                              root.appendingPathComponent("ui-https/ui.crt").path]
            let certOutput = Pipe()
            cert.standardOutput = certOutput
            cert.standardError = certOutput
            try cert.run()
            cert.waitUntilExit()
            let certSAN = String(decoding: certOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(whereSeparator: \.isNewline).filter { $0.contains("DNS:") }.joined(separator: " | ")
            #expect(certSAN.contains("DNS:compose-ui.localhost"))
            #expect(certSAN.contains("DNS:*.app.localhost"))
            #expect(!certSAN.contains("DNS:*.localhost"))
            #expect(wildcard.terminationStatus == 0, "wildcard TLS: \(wildcardResult); SAN: \(certSAN)")
            #expect(wildcardResult == "503")
            let curl = Process()
            curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            curl.arguments = ["--disable", "--silent", "--show-error", "--cacert", rootCertificate.path, "--noproxy", "*",
                              "--resolve", "compose-ui.localhost:\(tlsPort):127.0.0.1", httpsURL]
            let curlOutput = Pipe()
            curl.standardOutput = curlOutput
            curl.standardError = curlOutput
            try curl.run()
            curl.waitUntilExit()
            let tlsBody = curlOutput.fileHandleForReading.readDataToEndOfFile()
            #expect(curl.terminationStatus == 0, "curl: \(String(decoding: tlsBody, as: UTF8.self)); logs: \(logs.lines.joined(separator: " | "))")
            if curl.terminationStatus == 0 { #expect(tlsBody == html) }
            let savedPorts = try Data(contentsOf: runtimeStatus.appendingPathComponent("app-ports.json"))
            #expect(String(decoding: savedPorts, as: UTF8.self).contains("\"http\":\(routingPort)"))
            #expect(String(decoding: savedPorts, as: UTF8.self).contains("\"publicHttpReady\":true"))
            request.url = server.uiURL.appendingPathComponent("v1.24/ls")
            let (_, apiResponse) = try await session.data(for: request)
            #expect((apiResponse as? HTTPURLResponse)?.statusCode == 503)
            await server.stop()
            #expect(!server.isRunning)
            try await server.start(composeSocketURL: composeSocket, composeGatewaySocketURL: composeGatewaySocket)
            #expect(server.isRunning)
            let publicPID = try #require(server.processIdentifier)
            // Simulate a crash. SIGTERM starts workerd's graceful connection
            // drain, whose duration is not part of this restart check.
            try #require(kill(publicPID, SIGKILL) == 0)
            let deadline = ContinuousClock.now + .seconds(8)
            while server.isRunning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(!server.isRunning)
            try await server.start(composeSocketURL: composeSocket, composeGatewaySocketURL: composeGatewaySocket)
            #expect(server.isRunning)
            let restarted = Process()
            restarted.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            restarted.arguments = ["--disable", "--silent", "--show-error", "--cacert", rootCertificate.path, "--noproxy", "*",
                                   "--resolve", "compose-ui.localhost:\(tlsPort):127.0.0.1", httpsURL]
            let restartedOutput = Pipe()
            restarted.standardOutput = restartedOutput
            restarted.standardError = restartedOutput
            try restarted.run()
            restarted.waitUntilExit()
            let restartedBody = restartedOutput.fileHandleForReading.readDataToEndOfFile()
            #expect(restarted.terminationStatus == 0)
            if restarted.terminationStatus == 0 { #expect(restartedBody == html) }
        } catch {
            await server.stop()
            await compose.stop()
            throw error
        }
        await server.stop()
        await compose.stop()
    }

    @Test(arguments: [PrivilegedPortError.approvalRequired, .unavailable, .denied, .invalidSocket])
    func helperFailureStopsStartupBeforeCreatingState(failure: PrivilegedPortError) async throws {
        let macosRoot = try verifiedMacosRoot()
        let container = try makeSafeTempDir(name: "workerd-pending")
        defer { removeSafeTempDir(container, name: "workerd-pending") }
        let root = container.appendingPathComponent("state", isDirectory: true)
        let binary = macosRoot.appendingPathComponent(".build/workerd/workerd")
        let config = macosRoot.deletingLastPathComponent().appendingPathComponent("workerd/config.capnp")
        try #require(FileManager.default.isExecutableFile(atPath: binary.path))
        try #require(FileManager.default.fileExists(atPath: config.path))
        let server = WorkerdServer(executableURL: binary, configURL: config,
                                   portHelperURL: TestProducts.executable("port-helper"),
                                   stateURL: root, devtoolsURL: devtoolsAssets,
                                   runtimeStatusURL: root.appendingPathComponent("status"),
                                   managementPort: try freePort(), routingPort: 80, tlsPort: 443,
                                   acquirePrivilegedSockets: { throw failure }, log: { _ in })
        let absent = root.appendingPathComponent("missing.sock")
        do {
            try await server.start(composeSocketURL: absent, composeGatewaySocketURL: absent)
            await server.stop()
            Issue.record("Workerd must not start when the required port helper fails")
        } catch let error as PrivilegedPortError {
            #expect(error.localizedDescription == failure.localizedDescription)
        }
        #expect(!server.isRunning)
        #expect(!server.servingStandardPorts)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func missingPortHelperFailsBeforeRequestingSockets() async throws {
        let macosRoot = try verifiedMacosRoot()
        let container = try makeSafeTempDir(name: "workerd-missing")
        defer { removeSafeTempDir(container, name: "workerd-missing") }
        let root = container.appendingPathComponent("state", isDirectory: true)
        let missingHelper = root.appendingPathComponent("missing-port-helper")
        let requested = Mutex(false)
        let server = WorkerdServer(
            executableURL: macosRoot.appendingPathComponent(".build/workerd/workerd"),
            configURL: macosRoot.deletingLastPathComponent().appendingPathComponent("workerd/config.capnp"),
            portHelperURL: missingHelper,
            stateURL: root, devtoolsURL: devtoolsAssets,
            runtimeStatusURL: root.appendingPathComponent("status"),
            routingPort: 80, tlsPort: 443,
            acquirePrivilegedSockets: {
                requested.withLock { $0 = true }
                throw PrivilegedPortError.unavailable
            }, log: { _ in }
        )
        let absent = root.appendingPathComponent("missing.sock")
        do {
            try await server.start(composeSocketURL: absent, composeGatewaySocketURL: absent)
            await server.stop()
            Issue.record("Workerd must not start without its required port-helper executable")
        } catch WorkerdError.missingResource(let path) {
            #expect(path == missingHelper.path)
        }
        #expect(!requested.withLock { $0 })
        #expect(!server.isRunning)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func inheritedSocketsServeHTTPAndHTTPSDirectly() async throws {
        let macosRoot = try verifiedMacosRoot()
        let root = try makeSafeTempDir(name: "workerd-fd")
        defer { removeSafeTempDir(root, name: "workerd-fd") }
        let binary = macosRoot.appendingPathComponent(".build/workerd/workerd")
        let composeBinary = macosRoot.appendingPathComponent(".build/compose-server/docker-compose")
        try #require(FileManager.default.isExecutableFile(atPath: binary.path), "Run make workerd before runtime tests")
        try #require(FileManager.default.isExecutableFile(atPath: composeBinary.path), "Run make compose-server before runtime tests")
        let config = macosRoot.deletingLastPathComponent().appendingPathComponent("workerd/config.capnp")
        let managementPort = try freePort()
        let (httpFD, httpPort) = try listeningLoopbackSocket()
        let (httpsFD, httpsPort) = try listeningLoopbackSocket()
        let httpHandle = FileHandle(fileDescriptor: httpFD, closeOnDealloc: true)
        let httpsHandle = FileHandle(fileDescriptor: httpsFD, closeOnDealloc: true)
        let composeSocket = root.appendingPathComponent("compose.sock")
        let composeGatewaySocket = root.appendingPathComponent("compose-gateway.sock")
        let compose = ComposeServer(
            executableURL: composeBinary,
            stacksURL: root.appendingPathComponent("stacks", isDirectory: true),
            socketURL: composeSocket,
            gatewaySocketURL: composeGatewaySocket,
            relaySocketURL: root.appendingPathComponent("missing-relay.sock"),
            prepareBuilder: { _ in [:] },
            log: { _ in }
        )
        try await compose.start(dockerSocketURL: root.appendingPathComponent("missing-docker.sock"))
        let logs = LogCollector()
        let server = WorkerdServer(
            executableURL: binary, configURL: config,
            portHelperURL: TestProducts.executable("port-helper"),
            stateURL: root, devtoolsURL: devtoolsAssets,
            runtimeStatusURL: root.appendingPathComponent("runtime-status", isDirectory: true),
            maintenanceSocketURL: root.appendingPathComponent("maintenance.sock"),
            dockerSocketURL: root.appendingPathComponent("missing-docker.sock"),
            managementPort: managementPort, routingPort: 80, tlsPort: 443,
            acquirePrivilegedSockets: { PrivilegedPortSockets(http: httpHandle, https: httpsHandle) },
            log: { logs.lines.append($0) }
        )
        do { try await server.start(composeSocketURL: composeSocket, composeGatewaySocketURL: composeGatewaySocket) }
        catch {
            await compose.stop()
            Issue.record("workerd inherited-fd startup: \(error); logs: \(logs.lines.joined(separator: " | "))")
            throw error
        }
        do {
            #expect(server.servingStandardPorts)
            let rootCertificate = root.appendingPathComponent("ui-https/root.crt")
            let httpCurl = Process()
            httpCurl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            httpCurl.arguments = ["--disable", "--fail", "--silent", "--show-error", "--noproxy", "*",
                                  "--connect-to", "compose-ui.localhost:80:127.0.0.1:\(httpPort)",
                                  "http://compose-ui.localhost/"]
            let httpOutput = Pipe()
            httpCurl.standardOutput = httpOutput
            httpCurl.standardError = httpOutput
            try httpCurl.run()
            // Drain the pipe before waitUntilExit so larger responses cannot block on pipe buffer limits.
            let httpBody = httpOutput.fileHandleForReading.readDataToEndOfFile()
            httpCurl.waitUntilExit()
            let httpText = String(decoding: httpBody, as: UTF8.self)
            #expect(httpCurl.terminationStatus == 0,
                    "inherited HTTP: \(httpText); logs: \(logs.lines.joined(separator: " | "))")
            #expect(httpText.contains("<!doctype html>") || httpText.contains("<html"),
                    "inherited HTTP expected Compose UI HTML, got: \(httpText.prefix(200))")

            let httpsCurl = Process()
            httpsCurl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            httpsCurl.arguments = ["--disable", "--fail", "--silent", "--show-error", "--cacert", rootCertificate.path, "--noproxy", "*",
                                   "--connect-to", "compose-ui.localhost:443:127.0.0.1:\(httpsPort)",
                                   "https://compose-ui.localhost/"]
            let httpsOutput = Pipe()
            httpsCurl.standardOutput = httpsOutput
            httpsCurl.standardError = httpsOutput
            try httpsCurl.run()
            let httpsBody = httpsOutput.fileHandleForReading.readDataToEndOfFile()
            httpsCurl.waitUntilExit()
            #expect(httpsCurl.terminationStatus == 0,
                    "inherited HTTPS: \(String(decoding: httpsBody, as: UTF8.self)); logs: \(logs.lines.joined(separator: " | "))")
            #expect(httpsBody == httpBody)
        } catch {
            await server.stop()
            await compose.stop()
            throw error
        }
        await server.stop()
        await compose.stop()
    }

    private func listeningLoopbackSocket() throws -> (Int32, UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let found = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard found == 0 else {
            close(fd)
            throw POSIXError(.EINVAL)
        }
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    private func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(result == 0)
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let found = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        try #require(found == 0)
        return UInt16(bigEndian: address.sin_port)
    }
}
