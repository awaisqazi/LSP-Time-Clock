import Foundation
import Network

/// Wraps `NWPathMonitor` and reports reachability changes on the main
/// actor. The sync engine uses it to (a) skip doomed attempts while the
/// studio Wi-Fi is down, reporting "offline" instead of an error, and
/// (b) fire a sync the moment the network comes back.
@MainActor
final class ConnectivityMonitor {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.fez.LSP-Time-Clock.connectivity")
    private(set) var isOnline = true
    private var started = false

    /// Called on the main actor with the new value, only on transitions.
    var onChange: ((Bool) -> Void)?

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { @Sendable [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.update(online)
            }
        }
        monitor.start(queue: queue)
    }

    func stop() {
        monitor.cancel()
    }

    private func update(_ online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        onChange?(online)
    }
}
