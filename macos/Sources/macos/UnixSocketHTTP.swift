import Foundation
import Darwin

enum UnixSocketHTTP {
    struct Response: Sendable, Equatable {
        let status: Int
        /// Header names are lowercased; repeated headers keep the last value.
        let headers: [String: String]
        let body: Data
    }

    enum RequestError: LocalizedError, Equatable {
        case invalidRequest
        case unavailable(String)
        case invalidResponse
        case responseTooLarge

        var errorDescription: String? {
            switch self {
            case .invalidRequest: "The local request is not valid."
            case .unavailable(let path): "Could not reach the local service at \(path)."
            case .invalidResponse: "The local service returned an invalid HTTP response."
            case .responseTooLarge: "The local service response is too large."
            }
        }
    }

    /// Probe HTTP directly over AF_UNIX without spawning a helper. All I/O is
    /// nonblocking and shares one deadline, off the main actor.
    static func isReady(at socketURL: URL, path: String = "/_ping", timeout: Duration = .seconds(1)) async -> Bool {
        guard path.hasPrefix("/"), !path.contains("\r"), !path.contains("\n") else { return false }
        return await Task.detached {
            let request = "GET \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
            guard let line = exchange(socketURL: socketURL, request: request, deadline: .now + timeout) else { return false }
            let fields = line.split(separator: " ")
            guard fields.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(fields[0]),
                  let status = Int(fields[1]) else { return false }
            return (200..<300).contains(status)
        }.value
    }

    /// Send one HTTP/1.1 request with `Connection: close` and read the complete
    /// response. Supports Content-Length, chunked and close-delimited bodies.
    static func send(
        to socketURL: URL, method: String, path: String, host: String = "localhost",
        headers: [String: String] = [:], body: Data? = nil,
        timeout: Duration = .seconds(10), maximumResponseBytes: Int = 1 << 20
    ) async throws -> Response {
        let fields = [method, path, host] + headers.keys + headers.values
        guard path.hasPrefix("/"), !method.isEmpty, !method.contains(" "),
              // Check bytes: "\r\n" is one Character, so String.contains("\r") misses it.
              fields.allSatisfy({ !$0.utf8.contains(13) && !$0.utf8.contains(10) }),
              headers.keys.allSatisfy({ !$0.isEmpty && !$0.contains(":") }) else {
            throw RequestError.invalidRequest
        }
        var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        if let body { head += "Content-Length: \(body.count)\r\n" }
        let request = Array((head + "\r\n").utf8) + Array(body ?? Data())
        return try await Task.detached {
            let deadline = ContinuousClock.now + timeout
            guard let descriptor = connectSocket(socketURL: socketURL, deadline: deadline) else {
                throw RequestError.unavailable(socketURL.path)
            }
            defer { close(descriptor) }
            guard sendAll(descriptor, request, deadline: deadline) else { throw RequestError.unavailable(socketURL.path) }
            var received = [UInt8]()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                if let response = try parse(received, complete: false) { return response }
                guard received.count <= maximumResponseBytes else { throw RequestError.responseTooLarge }
                guard wait(descriptor, for: POLLIN, until: deadline) else { throw RequestError.unavailable(socketURL.path) }
                let count = recv(descriptor, &buffer, buffer.count, 0)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                if count == 0 {
                    guard let response = try parse(received, complete: true) else { throw RequestError.invalidResponse }
                    return response
                }
                guard count > 0 else { throw RequestError.unavailable(socketURL.path) }
                received.append(contentsOf: buffer.prefix(count))
            }
        }.value
    }

    /// Returns nil while more bytes are needed; `complete` means the peer closed.
    static func parse(_ bytes: [UInt8], complete: Bool) throws -> Response? {
        let separator: [UInt8] = [13, 10, 13, 10]
        guard let headerEnd = bytes.firstRange(of: separator)?.lowerBound else {
            if complete { throw RequestError.invalidResponse }
            return nil
        }
        let lines = String(decoding: bytes[..<headerEnd], as: UTF8.self).components(separatedBy: "\r\n")
        let statusFields = lines[0].split(separator: " ", maxSplits: 2)
        guard statusFields.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(statusFields[0]),
              let status = Int(statusFields[1]), (100...599).contains(status) else {
            throw RequestError.invalidResponse
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw RequestError.invalidResponse }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = Array(bytes[(headerEnd + separator.count)...])
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let decoded = try decodeChunked(body) else {
                if complete { throw RequestError.invalidResponse }
                return nil
            }
            return Response(status: status, headers: headers, body: Data(decoded))
        }
        if let lengthValue = headers["content-length"] {
            guard let length = Int(lengthValue), length >= 0 else { throw RequestError.invalidResponse }
            if body.count < length {
                if complete { throw RequestError.invalidResponse }
                return nil
            }
            return Response(status: status, headers: headers, body: Data(body.prefix(length)))
        }
        if status == 204 || status == 304 || (100..<200).contains(status) {
            return Response(status: status, headers: headers, body: Data())
        }
        return complete ? Response(status: status, headers: headers, body: Data(body)) : nil
    }

    private static func decodeChunked(_ bytes: [UInt8]) throws -> [UInt8]? {
        var output = [UInt8]()
        var index = 0
        while true {
            guard let lineEnd = bytes[index...].firstRange(of: [13, 10])?.lowerBound else { return nil }
            let sizeText = String(decoding: bytes[index..<lineEnd], as: UTF8.self)
                .split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16), size >= 0 else {
                throw RequestError.invalidResponse
            }
            index = lineEnd + 2
            if size == 0 { return output }
            guard bytes.count >= index + size + 2 else { return nil }
            output.append(contentsOf: bytes[index..<(index + size)])
            index += size + 2
        }
    }

    private static func exchange(socketURL: URL, request: String, deadline: ContinuousClock.Instant) -> String? {
        guard let descriptor = connectSocket(socketURL: socketURL, deadline: deadline) else { return nil }
        defer { close(descriptor) }
        guard sendAll(descriptor, Array(request.utf8), deadline: deadline) else { return nil }

        var response = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while response.count < 4096 {
            guard wait(descriptor, for: POLLIN, until: deadline) else { return nil }
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { return nil }
            response.append(contentsOf: buffer.prefix(count))
            if let end = response.firstIndex(of: 10) {
                return String(decoding: response[..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func connectSocket(socketURL: URL, deadline: ContinuousClock.Instant) -> Int32? {
        var address = sockaddr_un()
        let bytes = Array(socketURL.path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var enabled: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            close(descriptor)
            return nil
        }

        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected != 0 {
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: error))
            guard errno == EINPROGRESS || errno == EAGAIN,
                  wait(descriptor, for: POLLOUT, until: deadline),
                  getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                close(descriptor)
                return nil
            }
        }
        return descriptor
    }

    private static func sendAll(_ descriptor: Int32, _ request: [UInt8], deadline: ContinuousClock.Instant) -> Bool {
        var sent = 0
        while sent < request.count {
            guard wait(descriptor, for: POLLOUT, until: deadline) else { return false }
            let count = request.withUnsafeBytes {
                Darwin.send(descriptor, $0.baseAddress!.advanced(by: sent), request.count - sent, 0)
            }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { return false }
            sent += count
        }
        return true
    }

    private static func wait(_ descriptor: Int32, for events: Int32, until deadline: ContinuousClock.Instant) -> Bool {
        while ContinuousClock.now < deadline {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = Double(remaining.seconds) * 1000 + Double(remaining.attoseconds) / 1e15
            var descriptor = pollfd(fd: descriptor, events: Int16(events), revents: 0)
            let result = poll(&descriptor, 1, Int32(max(1, min(milliseconds, 1000))))
            if result < 0 && errno == EINTR { continue }
            if result == 0 { continue }
            return result > 0 && Int32(descriptor.revents) & (events | POLLHUP | POLLERR) != 0
        }
        return false
    }
}
