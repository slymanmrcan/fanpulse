import Foundation

/// Complete configuration for a thermal control profile.
public struct ThermalProfileConfig: Sendable, Equatable {
    public let name: String
    /// When `true`, fans remain fully under macOS automatic control (`F*Md = 0`, `Ftst = 0`).
    public let isAutomaticOnly: Bool
    public let curve: FanCurve
    public let smootherRiseTau: Double
    public let smootherFallTau: Double
    public let loadFeedforward: LoadFeedforward.Config
    public let rateBoost: ThermalRateEstimator.Config
    public let stabilizer: FanTargetStabilizer.Config
    public let safety: SafetyPolicy.Config

    public init(
        name: String,
        isAutomaticOnly: Bool = false,
        curve: FanCurve,
        smootherRiseTau: Double = 1.5,
        smootherFallTau: Double = 20.0,
        loadFeedforward: LoadFeedforward.Config = LoadFeedforward.Config(),
        rateBoost: ThermalRateEstimator.Config = ThermalRateEstimator.Config(),
        stabilizer: FanTargetStabilizer.Config = FanTargetStabilizer.Config(),
        safety: SafetyPolicy.Config = SafetyPolicy.Config()
    ) {
        self.name = name
        self.isAutomaticOnly = isAutomaticOnly
        self.curve = curve
        self.smootherRiseTau = smootherRiseTau
        self.smootherFallTau = smootherFallTau
        self.loadFeedforward = loadFeedforward
        self.rateBoost = rateBoost
        self.stabilizer = stabilizer
        self.safety = safety
    }
}

/// Built-in and custom thermal profiles:
/// - `silent`: macOS Auto at idle, gradual cooling from 70 °C, maximum at 85 °C.
/// - `balanced`: mild proactive cooling, ramps at 62 °C, 100% at 90 °C.
/// - `aggressiveBuild`: load-aware proactive cooling (>55% load for 4s → 35–50% floor, 55 °C start, ~75% at 75 °C, 100% at 84 °C, 15s post-load cooldown).
/// - `custom`: user-defined curve, load feedforward, and stabilizer parameters.
public enum ThermalProfile: Sendable, Equatable {
    case silent
    case balanced
    case aggressiveBuild
    case custom(ThermalProfileConfig)

    static let silentStartCelsius = 70.0
    static let silentReleaseCelsius = 67.0

    public var config: ThermalProfileConfig {
        switch self {
        case .silent:
            return ThermalProfileConfig(
                name: "Silent",
                curve: FanCurve(points: [
                    CurvePoint(celsius: Self.silentStartCelsius, speedFraction: 0.15),
                    CurvePoint(celsius: 85, speedFraction: 1.0),
                ], interpolation: .linear),
                smootherRiseTau: 0,
                smootherFallTau: 4,
                loadFeedforward: .disabled,
                rateBoost: .disabled,
                stabilizer: FanTargetStabilizer.Config(
                    fallCooldownSeconds: 3,
                    riseSlewRateRPMPerSec: 4000,
                    fallSlewRateRPMPerSec: 450
                )
            )

        case .balanced:
            return ThermalProfileConfig(
                name: "Balanced",
                isAutomaticOnly: false,
                curve: FanCurve(points: [
                    CurvePoint(celsius: 55, speedFraction: 0.0),
                    CurvePoint(celsius: 62, speedFraction: 0.15),
                    CurvePoint(celsius: 72, speedFraction: 0.45),
                    CurvePoint(celsius: 82, speedFraction: 0.75),
                    CurvePoint(celsius: 90, speedFraction: 1.0),
                ], interpolation: .pchip),
                smootherRiseTau: 2.5,
                smootherFallTau: 20.0,
                loadFeedforward: LoadFeedforward.Config(
                    enabled: true,
                    cpuThresholdPercent: 70.0,
                    gpuThresholdPercent: 70.0,
                    releaseHysteresisPercent: 10.0,
                    sustainSeconds: 4.0,
                    minFloorFraction: 0.20,
                    maxFloorFraction: 0.35
                ),
                rateBoost: ThermalRateEstimator.Config(
                    thresholdCelsiusPerSec: 3.0,
                    fullBoostRateCelsiusPerSec: 7.0,
                    maxBoostFraction: 0.15,
                    rateSmoothingTau: 2.0,
                    minActiveCelsius: 62.0
                ),
                stabilizer: FanTargetStabilizer.Config(
                    riseDwellSeconds: 2.0,
                    fallCooldownSeconds: 12.0,
                    riseSlewRateRPMPerSec: 550.0,
                    fallSlewRateRPMPerSec: 130.0,
                    deadbandRPM: 150.0
                )
            )

        case .aggressiveBuild:
            return ThermalProfileConfig(
                name: "Aggressive / Build",
                isAutomaticOnly: false,
                curve: FanCurve(points: [
                    CurvePoint(celsius: 45, speedFraction: 0.0),
                    CurvePoint(celsius: 55, speedFraction: 0.20),
                    CurvePoint(celsius: 65, speedFraction: 0.48),
                    CurvePoint(celsius: 75, speedFraction: 0.75),
                    CurvePoint(celsius: 84, speedFraction: 1.0),
                ], interpolation: .pchip),
                smootherRiseTau: 3.0,
                smootherFallTau: 20.0,
                loadFeedforward: LoadFeedforward.Config(
                    enabled: true,
                    cpuThresholdPercent: 55.0,
                    gpuThresholdPercent: 55.0,
                    releaseHysteresisPercent: 10.0,
                    sustainSeconds: 4.0,
                    minFloorFraction: 0.35,
                    maxFloorFraction: 0.50
                ),
                rateBoost: ThermalRateEstimator.Config(
                    thresholdCelsiusPerSec: 2.5,
                    fullBoostRateCelsiusPerSec: 6.0,
                    maxBoostFraction: 0.25,
                    rateSmoothingTau: 2.0,
                    minActiveCelsius: 60.0
                ),
                stabilizer: FanTargetStabilizer.Config(
                    riseDwellSeconds: 2.0,
                    fallCooldownSeconds: 15.0,
                    riseSlewRateRPMPerSec: 750.0,
                    fallSlewRateRPMPerSec: 140.0,
                    deadbandRPM: 150.0
                )
            )

        case .custom(let config):
            return config
        }
    }
}
