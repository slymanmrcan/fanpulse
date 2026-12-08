import Foundation
import ServiceManagement

/// Registration status of the embedded `SMAppService.daemon` privileged helper.
public enum HelperDaemonStatus: String, Sendable, Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
    case unknown
}

/// Manages installation, status inspection, and uninstallation of `FanControlHelper`
/// via Apple's native `SMAppService.daemon(plistName:)` (no `/usr/local`, no `sudoers`).
public struct HelperDaemonService: Sendable {
    public let plistName: String

    public init(plistName: String = HelperXPCConstants.daemonPlistName) {
        self.plistName = plistName
    }

    public var status: HelperDaemonStatus {
        let service = SMAppService.daemon(plistName: plistName)
        switch service.status {
        case .notRegistered:
            return .notRegistered
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        @unknown default:
            return .unknown
        }
    }

    public func register() throws {
        let service = SMAppService.daemon(plistName: plistName)
        try service.register()
    }

    public func unregister() async throws {
        let service = SMAppService.daemon(plistName: plistName)
        try await service.unregister()
    }

    /// Generates the canonical `Contents/Library/LaunchDaemons/<plistName>` property list dictionary:
    /// - `RunAtLoad = false` (on-demand launch via Mach service)
    /// - `ProcessType = Adaptive`
    /// - `BundleProgram = Contents/Library/LaunchDaemons/FanControlHelper`
    public static func launchdPlistDictionary(
        label: String = HelperXPCConstants.machServiceName,
        machServiceName: String = HelperXPCConstants.machServiceName,
        bundleProgram: String = "Contents/Library/LaunchDaemons/FanControlHelper"
    ) -> [String: Any] {
        [
            "Label": label,
            "BundleProgram": bundleProgram,
            "MachServices": [
                machServiceName: true
            ],
            "RunAtLoad": false,
            "ProcessType": "Adaptive",
            "EnablePressuredExit": false,
        ]
    }
}
