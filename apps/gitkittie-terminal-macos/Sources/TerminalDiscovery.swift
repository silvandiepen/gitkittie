import Foundation
import Network
import Observation

struct NearbyTerminalHost: Identifiable, Hashable, Sendable {
    static let serviceType = "_gkt-terminal._tcp"

    let name: String
    let address: String
    let pairingFingerprint: String?
    var id: String { address }
}

@MainActor
@Observable final class TerminalDiscovery {
    private(set) var hosts: [NearbyTerminalHost] = []
    private(set) var problem: String?
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        problem = nil
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: NearbyTerminalHost.serviceType, domain: "local."),
                                using: NWParameters())
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.hosts = Self.discoveredHosts(in: results)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .ready: self.problem = nil
                case .waiting(let error), .failed(let error):
                    if case .dns(-65570) = error {
                        self.problem = "Allow Local Network access in Settings to find nearby hosts."
                    } else {
                        self.problem = "Couldn’t find nearby hosts. \(error.localizedDescription)"
                    }
                default: break
                }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    private static func discoveredHosts(in results: Set<NWBrowser.Result>) -> [NearbyTerminalHost] {
        let found = results.compactMap { result -> NearbyTerminalHost? in
            guard case .service(let name, _, _, _) = result.endpoint,
                  case .bonjour(let record) = result.metadata,
                  record["protocol"] == "1",
                  let address = record["url"],
                  let parts = URLComponents(string: address),
                  parts.scheme == "https",
                  let host = try? TerminalHost(name: name, address: address) else { return nil }
            return NearbyTerminalHost(name: host.name, address: host.url.absoluteString,
                                      pairingFingerprint: record["pairing"])
        }
        var addresses: Set<String> = []
        return found.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.address < $1.address : order == .orderedAscending
        }.filter { addresses.insert($0.address).inserted }
    }
}
