import Foundation
import IOKit.ps

/// System power source detected via IOKit Power Sources (`IOPSCopyPowerSourcesInfo`).
public enum PowerSource: String, Sendable, Equatable {
    case ac
    case battery
    case unknown
}

/// Abstraction for querying current power source (enables hardware-free unit testing).
public protocol PowerSourceProvider: Sendable {
    func currentPowerSource() -> PowerSource
}

/// Live IOKit power-source reader using `IOPSCopyPowerSourcesInfo`.
/// Desktop Macs (such as Mac mini M4 `Mac16,10`) with no battery report `.ac`.
public struct LivePowerSourceProvider: PowerSourceProvider, Sendable {
    public init() {}

    public func currentPowerSource() -> PowerSource {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return .ac
        }
        guard let providing = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String? else {
            return .ac
        }
        if providing == kIOPSBatteryPowerValue {
            return .battery
        }
        if providing == kIOPSACPowerValue || providing == "UPS Power" {
            return .ac
        }
        return .unknown
    }
}

/// User-configurable live metrics shown in the macOS menu bar (`NSStatusItem`).
public struct MenuBarDisplayOptions: Sendable, Equatable, Codable {
    public var showTemperature: Bool
    public var showCPULoad: Bool
    public var showGPULoad: Bool
    public var showFanRPM: Bool

    public init(
        showTemperature: Bool = true,
        showCPULoad: Bool = false,
        showGPULoad: Bool = false,
        showFanRPM: Bool = true
    ) {
        self.showTemperature = showTemperature
        self.showCPULoad = showCPULoad
        self.showGPULoad = showGPULoad
        self.showFanRPM = showFanRPM
    }

    public var hasLiveMetrics: Bool {
        showTemperature || showCPULoad || showGPULoad || showFanRPM
    }
}

/// Power-aware polling interval policy:
/// - AC power: `2.0 s` default (user-configurable `1.0...10.0 s`).
/// - Battery power: `10.0 s` default (auto-switched via `IOPSCopyPowerSourcesInfo`).
/// - Silent (automatic) mode + Popover closed + no live menu bar metrics: paused (`nil` interval, 0% CPU).
public struct PollingIntervalPolicy: Sendable, Equatable, Codable {
    public static let minACInterval: Double = 1.0
    public static let maxACInterval: Double = 10.0

    public var acIntervalSeconds: Double {
        didSet { acIntervalSeconds = Self.clampAC(acIntervalSeconds) }
    }
    public var batteryIntervalSeconds: Double

    public init(
        acIntervalSeconds: Double = 2.0,
        batteryIntervalSeconds: Double = 10.0
    ) {
        self.acIntervalSeconds = Self.clampAC(acIntervalSeconds)
        self.batteryIntervalSeconds = max(2.0, min(30.0, batteryIntervalSeconds))
    }

    private static func clampAC(_ value: Double) -> Double {
        guard value.isFinite else { return 2.0 }
        return min(maxACInterval, max(minACInterval, value))
    }

    /// Returns the desired polling interval in seconds, or `nil` when polling should pause completely.
    public func effectiveInterval(
        powerSource: PowerSource,
        isAutomaticOnly: Bool,
        isPopoverVisible: Bool,
        menuBarOptions: MenuBarDisplayOptions
    ) -> Double? {
        if isAutomaticOnly && !isPopoverVisible && !menuBarOptions.hasLiveMetrics {
            return nil
        }

        switch powerSource {
        case .battery:
            return batteryIntervalSeconds
        case .ac, .unknown:
            return acIntervalSeconds
        }
    }

    /// Returns whether the poller needs to sample the full sensor inventory or only lightweight metrics.
    public func shouldPollFullSensorSuite(
        isAutomaticOnly: Bool,
        isPopoverVisible: Bool
    ) -> Bool {
        !isAutomaticOnly || isPopoverVisible
    }
}
