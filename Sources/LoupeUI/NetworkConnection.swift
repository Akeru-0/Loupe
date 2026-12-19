import Foundation
import Network

/// Whether the Mac has a network connection. Tests use a fake one.
@MainActor protocol NetworkConnection: AnyObject {
    /// Called with whether the Mac is online: now, and whenever that changes.
    func observe(_ onChange: @escaping @MainActor @Sendable (Bool) -> Void)
}

/// Online means any usable network, even one without the internet behind it.
final class MacNetwork: NetworkConnection {
    private var monitor: NWPathMonitor?

    func observe(_ onChange: @escaping @MainActor @Sendable (Bool) -> Void) {
        monitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let isOnline = path.status == .satisfied
            MainActor.assumeIsolated { onChange(isOnline) }
        }
        monitor.start(queue: .main)
        self.monitor = monitor
    }
}
