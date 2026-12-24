import Foundation

/// Observe the image-owned relay through the exposed socket. Its process and
/// executable files belong to the VM image, not to a host deployment directory.
actor GuestRelay {
    static let shared = GuestRelay()
    private var nextCheck = Date.distantPast
    private var unavailable = false

    func reconcile() async throws {
        guard Date() >= nextCheck else {
            if unavailable { throw GuestRelayError.unavailable }
            return
        }
        guard await UnixSocketHTTP.isReady(at: SmolVMSetup.dockerSocketURL) else {
            nextCheck = Date().addingTimeInterval(1)
            return
        }
        nextCheck = Date().addingTimeInterval(1)
        guard await UnixSocketHTTP.isReady(at: SmolVMSetup.relaySocketURL, path: "/health") else {
            unavailable = true
            throw GuestRelayError.unavailable
        }
        unavailable = false
        nextCheck = Date().addingTimeInterval(15)
    }

    func reset() {
        nextCheck = .distantPast
        unavailable = false
    }
}

enum GuestRelayError: LocalizedError {
    case unavailable
    var errorDescription: String? {
        "The VM's application relay is not ready. Check the runtime log for its startup error."
    }
}
