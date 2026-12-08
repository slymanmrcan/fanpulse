import Foundation
import ServiceManagement

/// Status of the app's `SMAppService.mainApp` Launch at Login registration.
public enum LaunchAtLoginStatus: Sendable, Equatable {
    case enabled
    case requiresApproval
    case notRegistered
    case outsideAppBundle
    case unknown

    public var isEnabled: Bool {
        self == .enabled
    }
}

/// Thin, safe wrapper around `SMAppService.mainApp` for macOS Login Items.
/// Automatically detects bare CLI / non-bundle launches to avoid spurious errors.
public struct LaunchAtLoginService: Sendable {
    public init() {}

    public var isRunningInsideAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    public var status: LaunchAtLoginStatus {
        guard isRunningInsideAppBundle else {
            return .outsideAppBundle
        }
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered:
            return .notRegistered
        case .notFound:
            return .outsideAppBundle
        @unknown default:
            return .unknown
        }
    }

    public func setEnabled(_ enabled: Bool) throws {
        guard isRunningInsideAppBundle else { return }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
