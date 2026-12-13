import Foundation
import ThermalControlCore

/// User-selectable operating mode in `MonitorApp`.
public enum ProfileMode: String, Sendable, CaseIterable, Equatable, Codable, Identifiable {
    case silent
    case balanced
    case aggressiveBuild
    case custom
    case manual

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .silent:
            return "Silent"
        case .balanced:
            return "Balanced"
        case .aggressiveBuild:
            return "Aggressive / Build"
        case .custom:
            return "Custom"
        case .manual:
            return "Manual"
        }
    }

    public var shortDescription: String {
        switch self {
        case .silent:
            return "macOS Auto at idle, 70°C ramp, 85°C maximum"
        case .balanced:
            return "Mildly proactive, 62°C ramp, 90°C 100%"
        case .aggressiveBuild:
            return "Load >55% (4s) pre-spin, 84°C 100%, 15s cooldown"
        case .custom:
            return "Custom temperature curve & load sensitivity"
        case .manual:
            return "Fixed target RPM (thermal safety floor active)"
        }
    }

    /// All selectable profiles can request cooling. A safety stop is independent of the profile.
    public var isAutomaticOnly: Bool { false }
}

/// Serializable user settings for custom curve, load feedforward, manual RPM, and polling.
public struct CustomCurveSettings: Sendable, Equatable, Codable {
    public struct Point: Sendable, Equatable, Codable {
        public var celsius: Double
        public var speedFraction: Double

        public init(celsius: Double, speedFraction: Double) {
            self.celsius = celsius
            self.speedFraction = min(1.0, max(0.0, speedFraction))
        }
    }

    public var points: [Point]
    public var usePCHIP: Bool
    public var loadFeedforwardEnabled: Bool
    public var cpuLoadThresholdPercent: Double
    public var gpuLoadThresholdPercent: Double
    public var loadSustainSeconds: Double
    public var loadMinFloorFraction: Double
    public var loadMaxFloorFraction: Double
    public var rateBoostEnabled: Bool
    public var cooldownSeconds: Double

    public init(
        points: [Point] = [
            Point(celsius: 45, speedFraction: 0.0),
            Point(celsius: 55, speedFraction: 0.20),
            Point(celsius: 65, speedFraction: 0.48),
            Point(celsius: 75, speedFraction: 0.75),
            Point(celsius: 84, speedFraction: 1.0),
        ],
        usePCHIP: Bool = true,
        loadFeedforwardEnabled: Bool = true,
        cpuLoadThresholdPercent: Double = 55.0,
        gpuLoadThresholdPercent: Double = 55.0,
        loadSustainSeconds: Double = 4.0,
        loadMinFloorFraction: Double = 0.35,
        loadMaxFloorFraction: Double = 0.50,
        rateBoostEnabled: Bool = true,
        cooldownSeconds: Double = 15.0
    ) {
        self.points = points
        self.usePCHIP = usePCHIP
        self.loadFeedforwardEnabled = loadFeedforwardEnabled
        self.cpuLoadThresholdPercent = cpuLoadThresholdPercent
        self.gpuLoadThresholdPercent = gpuLoadThresholdPercent
        self.loadSustainSeconds = loadSustainSeconds
        self.loadMinFloorFraction = loadMinFloorFraction
        self.loadMaxFloorFraction = loadMaxFloorFraction
        self.rateBoostEnabled = rateBoostEnabled
        self.cooldownSeconds = cooldownSeconds
    }

    public func toThermalProfileConfig() -> ThermalProfileConfig {
        let curvePoints = points.map { CurvePoint(celsius: $0.celsius, speedFraction: $0.speedFraction) }
        let curve = FanCurve(points: curvePoints, interpolation: usePCHIP ? .pchip : .linear)
        let feedforward = LoadFeedforward.Config(
            enabled: loadFeedforwardEnabled,
            cpuThresholdPercent: cpuLoadThresholdPercent,
            gpuThresholdPercent: gpuLoadThresholdPercent,
            releaseHysteresisPercent: 10.0,
            sustainSeconds: loadSustainSeconds,
            minFloorFraction: loadMinFloorFraction,
            maxFloorFraction: loadMaxFloorFraction
        )
        let rateBoost: ThermalRateEstimator.Config = rateBoostEnabled
            ? ThermalRateEstimator.Config(
                thresholdCelsiusPerSec: 2.5,
                fullBoostRateCelsiusPerSec: 6.0,
                maxBoostFraction: 0.25,
                rateSmoothingTau: 2.0,
                minActiveCelsius: 60.0
            )
            : .disabled
        let stabilizer = FanTargetStabilizer.Config(
            riseDwellSeconds: 2.0,
            fallCooldownSeconds: max(0.0, min(60.0, cooldownSeconds)),
            riseSlewRateRPMPerSec: 750.0,
            fallSlewRateRPMPerSec: 140.0,
            deadbandRPM: 150.0
        )
        return ThermalProfileConfig(
            name: "Custom",
            isAutomaticOnly: false,
            curve: curve,
            smootherRiseTau: 3.0,
            smootherFallTau: 20.0,
            loadFeedforward: feedforward,
            rateBoost: rateBoost,
            stabilizer: stabilizer
        )
    }
}

/// Complete persisted user configuration (100% local `UserDefaults`, zero network).
public struct MonitorPreferences: Sendable, Equatable, Codable {
    public var profileMode: ProfileMode
    public var manualTargetsRPM: [Int: Double]
    public var customCurve: CustomCurveSettings
    public var menuBarDisplay: MenuBarDisplayOptions
    public var pollingPolicy: PollingIntervalPolicy
    public var globalHotkeyEnabled: Bool
    // Persist a fan fault until explicit profile selection. Screen lock sets
    // this only on the transient copy passed to the poller.
    package var automaticOnly = false

    public init(
        profileMode: ProfileMode = .silent,
        manualTargetsRPM: [Int: Double] = [:],
        customCurve: CustomCurveSettings = CustomCurveSettings(),
        menuBarDisplay: MenuBarDisplayOptions = MenuBarDisplayOptions(),
        pollingPolicy: PollingIntervalPolicy = PollingIntervalPolicy(),
        globalHotkeyEnabled: Bool = true
    ) {
        self.profileMode = profileMode
        self.manualTargetsRPM = manualTargetsRPM
        self.customCurve = customCurve
        self.menuBarDisplay = menuBarDisplay
        self.pollingPolicy = pollingPolicy
        self.globalHotkeyEnabled = globalHotkeyEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case profileMode
        case manualTargetsRPM
        case customCurve
        case menuBarDisplay
        case pollingPolicy
        case globalHotkeyEnabled
        case automaticOnly
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.profileMode = try container.decodeIfPresent(ProfileMode.self, forKey: .profileMode) ?? .silent
        self.manualTargetsRPM = try container.decodeIfPresent([Int: Double].self, forKey: .manualTargetsRPM) ?? [:]
        self.customCurve = try container.decodeIfPresent(CustomCurveSettings.self, forKey: .customCurve) ?? CustomCurveSettings()
        self.menuBarDisplay = try container.decodeIfPresent(MenuBarDisplayOptions.self, forKey: .menuBarDisplay) ?? MenuBarDisplayOptions()
        self.pollingPolicy = try container.decodeIfPresent(PollingIntervalPolicy.self, forKey: .pollingPolicy) ?? PollingIntervalPolicy()
        self.globalHotkeyEnabled = try container.decodeIfPresent(Bool.self, forKey: .globalHotkeyEnabled) ?? true
        // Legacy Silent also represented an RPM safety stop. Only a new selection can clear it.
        self.automaticOnly = try container.decodeIfPresent(Bool.self, forKey: .automaticOnly) ?? (profileMode == .silent)
    }

    public func resolvedThermalProfile() -> ThermalProfile {
        if automaticOnly {
            return .custom(ThermalProfileConfig(name: "macOS Auto", isAutomaticOnly: true, curve: FanCurve(points: [])))
        }
        switch profileMode {
        case .silent:
            return .silent
        case .balanced:
            return .balanced
        case .aggressiveBuild:
            return .aggressiveBuild
        case .custom:
            return .custom(customCurve.toThermalProfileConfig())
        case .manual:
            // Manual mode bypasses curve evaluation in HardwarePoller, while SafetyPolicy remains active.
            return .aggressiveBuild
        }
    }
}
