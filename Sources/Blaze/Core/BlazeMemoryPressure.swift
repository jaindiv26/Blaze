import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Reason a memory purge was triggered in Blaze.
public enum BlazeMemoryPurgeReason: String, Sendable, Equatable {
    case uiApplicationMemoryWarning
    case systemMemoryPressure
    case manual
}

/// Observes iOS OOM / low-memory notifications (`UIApplication.didReceiveMemoryWarningNotification`)
/// and kernel `DispatchSource` memory-pressure events (`.warning` / `.critical`), invoking a purge
/// handler to immediately drop all in-memory cached assets without deleting disk caches.
internal final class BlazeMemoryPressureMonitor: @unchecked Sendable {
    private let onPurge: @Sendable (BlazeMemoryPurgeReason) -> Void
    private let tokensLock = BlazeLock<[NSObjectProtocol]>([])
    private let pressureSource: (any DispatchSourceMemoryPressure)?
    internal private(set) var pressureEventHandler: (@Sendable () -> Void)?

    init(enabled: Bool, onPurge: @escaping @Sendable (BlazeMemoryPurgeReason) -> Void) {
        self.onPurge = onPurge

        guard enabled else {
            self.pressureSource = nil
            self.pressureEventHandler = nil
            return
        }

        #if canImport(UIKit)
        let appToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            onPurge(.uiApplicationMemoryWarning)
        }
        tokensLock.withLock { $0.append(appToken) }
        #endif

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        self.pressureSource = source
        self.pressureEventHandler = nil

        let handler: @Sendable () -> Void = { [weak self] in
            self?.trigger(.systemMemoryPressure)
        }
        self.pressureEventHandler = handler
        source.setEventHandler(handler: handler)
        source.resume()
    }

    internal func trigger(_ reason: BlazeMemoryPurgeReason) {
        onPurge(reason)
    }

    deinit {
        let tokens = tokensLock.withLock { current -> [NSObjectProtocol] in
            let copy = current
            current.removeAll()
            return copy
        }
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
        pressureSource?.cancel()
    }
}
