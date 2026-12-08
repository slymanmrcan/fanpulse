import Darwin
import Foundation
import Synchronization

/// Installs `DispatchSource.makeSignalSource` handlers for `SIGTERM` and `SIGINT`
/// so the root daemon always releases manual fan control cleanly before exiting.
public final class SignalGuard: Sendable {
    private struct SourceBox: @unchecked Sendable {
        var sources: [DispatchSourceSignal] = []
    }

    private let queue = DispatchQueue(label: "com.fanpulse.helper.signals", qos: .userInitiated)
    private let box = Mutex(SourceBox())

    public init() {}

    deinit {
        cancel()
    }

    /// Registers handlers for the given POSIX signals (default: `SIGTERM` and `SIGINT`).
    /// The callback is guaranteed to execute at most once.
    public func install(
        signals: [Int32] = [SIGTERM, SIGINT],
        onTerminate: @escaping @Sendable (Int32) -> Void
    ) {
        let fired = Mutex(false)

        box.withLock { state in
            for sig in signals {
                Darwin.signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
                source.setEventHandler {
                    let shouldRun = fired.withLock { already -> Bool in
                        if already { return false }
                        already = true
                        return true
                    }
                    if shouldRun {
                        onTerminate(sig)
                    }
                }
                source.resume()
                state.sources.append(source)
            }
        }
    }

    public func cancel() {
        let sources: [DispatchSourceSignal] = box.withLock { state in
            let current = state.sources
            state.sources.removeAll()
            return current
        }
        for source in sources {
            source.cancel()
        }
    }
}
