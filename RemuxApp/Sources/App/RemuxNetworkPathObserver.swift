import Foundation
import Network

/// The network path as the root model needs it: whether it is usable now. The first offline report and subsequent path changes reach the model.
protocol RemuxNetworkPathObserving: AnyObject, Sendable {
    var isUsable: Bool { get }
}

extension RemuxNetworkPathObserver: RemuxNetworkPathObserving {}

/// A lost path changes the library's status. Only a usable path change should probe existing connections.
final class RemuxNetworkPathObserver: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var lastPath: NWPath?

    init(onPathChange: @escaping @Sendable () -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let previous = self.lock.withLock { () -> NWPath? in
                defer { self.lastPath = path }
                return self.lastPath
            }
            // Before the first report we assume a usable path. An on-demand route can be brought up by a dial.
            if let previous {
                guard previous != path else { return }
            } else if path.status != .unsatisfied {
                return
            }
            onPathChange()
        }
        monitor.start(queue: DispatchQueue(label: "dev.remux.network-path", qos: .utility))
    }

    deinit {
        monitor.cancel()
    }

    /// Whether the last reported path was usable; true before the first report, so nothing waits on it.
    var isUsable: Bool {
        lock.withLock { lastPath.map { $0.status != .unsatisfied } ?? true }
    }
}
