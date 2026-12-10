import Foundation
import Network

/// Lightweight reachability flag backed by a single long-lived `NWPathMonitor`.
///
/// The rotation engine only needs a yes/no "do we have a usable path right now"
/// before it hits Unsplash — not per-request probing. We start one monitor at
/// app launch and read `isConnected` synchronously on the main actor.
@MainActor
@Observable
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    /// Defaults to `true` so a not-yet-started monitor never falsely blocks a
    /// rotation. The first path update (usually within milliseconds of start)
    /// corrects it.
    private(set) var isConnected: Bool = true

    @ObservationIgnored
    private let monitor = NWPathMonitor()
    @ObservationIgnored
    private let queue = DispatchQueue(label: "me.ethanpan.paperpaper.network-monitor")
    @ObservationIgnored
    private var started = false

    /// Callbacks fired whenever connectivity FLIPS. The rotation engine uses
    /// this to retry a deferred rotation the moment the network comes back,
    /// instead of sitting out the remainder of its backoff.
    @ObservationIgnored
    private var changeHandlers: [(Bool) -> Void] = []

    private init() {}

    /// Register a connectivity-change observer. Fires on transitions only, on
    /// the main actor. Handlers live for the lifetime of the process — only
    /// long-lived singletons register here.
    func onChange(_ handler: @escaping (Bool) -> Void) {
        changeHandlers.append(handler)
    }

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.isConnected != connected else { return }
                self.isConnected = connected
                for handler in self.changeHandlers { handler(connected) }
            }
        }
        monitor.start(queue: queue)
    }
}
