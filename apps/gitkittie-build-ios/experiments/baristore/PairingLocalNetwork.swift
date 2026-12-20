import Foundation
import Network

@MainActor
final class PairingLocalNetwork {
    private static let serviceType = "_remotepairing-pairable-host._tcp"
    private var state: NWBrowser.State = .setup

    func waitForAccess(isCancelled: () -> Bool) async throws {
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: "local."), using: .tcp)
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.state = state }
        }
        browser.start(queue: .main)
        defer { browser.cancel() }

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(45)
        // The browser may wait here while the system alert is on screen.
        while clock.now < deadline {
            if isCancelled() { throw CancellationError() }
            switch state {
            case .ready: return
            case .failed(let error): throw AccessError.failed(error)
            case .cancelled: throw CancellationError()
            default: break
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AccessError.unavailable
    }

    enum AccessError: LocalizedError {
        case failed(NWError)
        case unavailable

        var errorDescription: String? {
            switch self {
            case .unavailable:
                "Local Network access isn’t ready. Allow it in GitKittie Build’s settings, then try pairing again."
            case .failed(let error):
                "The local discovery check couldn’t start. \(error.localizedDescription)"
            }
        }
    }
}
