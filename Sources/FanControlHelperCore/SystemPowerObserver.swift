import Foundation
import IOKit
import IOKit.pwr_mgt
import Synchronization

/// Observes macOS system sleep and wake events via `IORegisterForSystemPower`.
/// - `kIOMessageCanSystemSleep`: immediately allows sleep (`IOAllowPowerChange`).
/// - `kIOMessageSystemWillSleep`: synchronously invokes `onWillSleep()` (to release fans to macOS automatic)
///   and ALWAYS calls `IOAllowPowerChange` so sleep is never blocked.
/// - `kIOMessageSystemHasPoweredOn`: invokes `onDidWake()` (to invalidate SMC caches and resume emergency cooling if needed).
public final class SystemPowerObserver: Sendable {
    // Fixed IOKit ABI constants from <IOKit/IOMessage.h>:
    // iokit_common_msg(sub) = (0xE0000000 | sub)
    public static let messageCanSystemSleep: UInt32 = 0xE000_0270
    public static let messageSystemWillSleep: UInt32 = 0xE000_0280
    public static let messageSystemHasPoweredOn: UInt32 = 0xE000_0300

    private struct HandleBox: @unchecked Sendable {
        var rootPort: io_connect_t = IO_OBJECT_NULL
        var notifyPort: IONotificationPortRef?
        var notifier: io_object_t = IO_OBJECT_NULL
        var isRunning: Bool = false
    }

    private let onWillSleep: @Sendable () -> Void
    private let onDidWake: @Sendable () -> Void
    private let queue = DispatchQueue(label: "com.fanpulse.helper.power", qos: .userInitiated)
    private let handles = Mutex(HandleBox())

    public init(
        onWillSleep: @escaping @Sendable () -> Void,
        onDidWake: @escaping @Sendable () -> Void
    ) {
        self.onWillSleep = onWillSleep
        self.onDidWake = onDidWake
    }

    deinit {
        stop()
    }

    /// Starts observing system power events. Returns `true` if registration succeeded.
    @discardableResult
    public func start() -> Bool {
        handles.withLock { box in
            guard !box.isRunning else { return true }

            var notifyPort: IONotificationPortRef?
            var notifier: io_object_t = IO_OBJECT_NULL
            let refcon = Unmanaged.passUnretained(self).toOpaque()

            let rootPort = IORegisterForSystemPower(
                refcon,
                &notifyPort,
                Self.powerCallback,
                &notifier
            )

            guard rootPort != IO_OBJECT_NULL, let port = notifyPort else {
                if let port = notifyPort {
                    IONotificationPortDestroy(port)
                }
                return false
            }

            IONotificationPortSetDispatchQueue(port, queue)
            box.rootPort = rootPort
            box.notifyPort = port
            box.notifier = notifier
            box.isRunning = true
            return true
        }
    }

    /// Deregisters from system power notifications and releases IOKit handles.
    public func stop() {
        let toRelease: (io_connect_t, IONotificationPortRef?, io_object_t) = handles.withLock { box in
            guard box.isRunning else {
                return (IO_OBJECT_NULL, nil, IO_OBJECT_NULL)
            }
            box.isRunning = false
            let result = (box.rootPort, box.notifyPort, box.notifier)
            box.rootPort = IO_OBJECT_NULL
            box.notifyPort = nil
            box.notifier = IO_OBJECT_NULL
            return result
        }

        var notifier = toRelease.2
        if notifier != IO_OBJECT_NULL {
            IODeregisterForSystemPower(&notifier)
        }
        if let port = toRelease.1 {
            IONotificationPortSetDispatchQueue(port, nil)
            IONotificationPortDestroy(port)
        }
        if toRelease.0 != IO_OBJECT_NULL {
            IOServiceClose(toRelease.0)
        }
    }

    private func handlePowerMessage(messageType: UInt32, messageArgument: UnsafeMutableRawPointer?) {
        let rootPort = handles.withLock { $0.rootPort }
        let notificationID = Int(bitPattern: messageArgument)

        switch messageType {
        case Self.messageCanSystemSleep:
            if rootPort != IO_OBJECT_NULL {
                IOAllowPowerChange(rootPort, notificationID)
            }

        case Self.messageSystemWillSleep:
            onWillSleep()
            if rootPort != IO_OBJECT_NULL {
                IOAllowPowerChange(rootPort, notificationID)
            }

        case Self.messageSystemHasPoweredOn:
            onDidWake()

        default:
            break
        }
    }

    private static let powerCallback: IOServiceInterestCallback = { refcon, _, messageType, messageArgument in
        guard let refcon else { return }
        let observer = Unmanaged<SystemPowerObserver>.fromOpaque(refcon).takeUnretainedValue()
        observer.handlePowerMessage(messageType: messageType, messageArgument: messageArgument)
    }
}
