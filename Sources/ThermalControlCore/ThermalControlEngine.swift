import Foundation
import HardwareSensors
import LoadSampler

/// Input for a single deterministic tick of `ThermalControlEngine`.
public struct ControlTickInput: Sendable, Equatable {
    public let readings: [TemperatureReading]
    public let load: SystemLoadSnapshot
    public let fans: [FanHardwareCapabilities.FanBounds]
    public let dt: Double

    public init(
        readings: [TemperatureReading],
        load: SystemLoadSnapshot = SystemLoadSnapshot(cpuPercent: nil, gpuPercent: nil),
        fans: [FanHardwareCapabilities.FanBounds],
        dt: Double
    ) {
        self.readings = readings
        self.load = load
        self.fans = fans
        self.dt = dt
    }
}

/// Reason the control engine decided to release fans back to macOS automatic control.
public enum AutomaticReleaseReason: Sendable, Equatable {
    case silentProfile
    case sensorFault(consecutiveMisses: Int)
}

/// High-level action produced by `ThermalControlEngine.evaluate(_:)`.
public enum ControlAction: Sendable, Equatable {
    case releaseToAutomatic(reason: AutomaticReleaseReason)
    case applyTargets(targets: [Int: Double], shouldWrite: Bool, isEmergency: Bool)
}

/// Full diagnostic output of one `ThermalControlEngine` evaluation tick.
public struct ControlEvaluation: Sendable, Equatable {
    public let action: ControlAction
    public let aggregates: ThermalAggregates
    public let smoothedPrimaryCelsius: Double?
    public let rateCelsiusPerSec: Double
    public let curveFraction: Double
    public let loadFloorFraction: Double
    public let rateBoostFraction: Double
    public let combinedFraction: Double
    public let safetyDecision: SafetyDecision

    public init(
        action: ControlAction,
        aggregates: ThermalAggregates,
        smoothedPrimaryCelsius: Double?,
        rateCelsiusPerSec: Double,
        curveFraction: Double,
        loadFloorFraction: Double,
        rateBoostFraction: Double,
        combinedFraction: Double,
        safetyDecision: SafetyDecision
    ) {
        self.action = action
        self.aggregates = aggregates
        self.smoothedPrimaryCelsius = smoothedPrimaryCelsius
        self.rateCelsiusPerSec = rateCelsiusPerSec
        self.curveFraction = curveFraction
        self.loadFloorFraction = loadFloorFraction
        self.rateBoostFraction = rateBoostFraction
        self.combinedFraction = combinedFraction
        self.safetyDecision = safetyDecision
    }
}

/// Pure, deterministic, hardware-free thermal control engine.
/// Pipeline:
/// `SensorAggregator` → `TemperatureSmoother` + `ThermalRateEstimator` + `LoadFeedforward`
/// → `FanCurve` (Linear/PCHIP) → `SafetyPolicy` → per-fan `FanTargetStabilizer`.
public struct ThermalControlEngine: Sendable {
    public private(set) var profile: ThermalProfile
    private var smoother: TemperatureSmoother
    private var rateEstimator: ThermalRateEstimator
    private var loadFeedforward: LoadFeedforward
    private var safetyPolicy: SafetyPolicy
    private var stabilizers: [Int: FanTargetStabilizer] = [:]

    public init(profile: ThermalProfile = .aggressiveBuild) {
        self.profile = profile
        let cfg = profile.config
        self.smoother = TemperatureSmoother(
            riseTimeConstant: cfg.smootherRiseTau,
            fallTimeConstant: cfg.smootherFallTau
        )
        self.rateEstimator = ThermalRateEstimator(config: cfg.rateBoost)
        self.loadFeedforward = LoadFeedforward(config: cfg.loadFeedforward)
        self.safetyPolicy = SafetyPolicy(config: cfg.safety)
    }

    public mutating func setProfile(_ newProfile: ThermalProfile) {
        self.profile = newProfile
        let cfg = newProfile.config
        self.smoother = TemperatureSmoother(
            riseTimeConstant: cfg.smootherRiseTau,
            fallTimeConstant: cfg.smootherFallTau
        )
        self.rateEstimator = ThermalRateEstimator(config: cfg.rateBoost)
        self.loadFeedforward = LoadFeedforward(config: cfg.loadFeedforward)
        self.safetyPolicy = SafetyPolicy(config: cfg.safety)
        self.stabilizers.removeAll()
    }

    public mutating func reset() {
        smoother.reset()
        rateEstimator.reset()
        loadFeedforward.reset()
        safetyPolicy.reset()
        stabilizers.removeAll()
    }

    public mutating func evaluate(_ input: ControlTickInput) -> ControlEvaluation {
        let cfg = profile.config
        let aggregates = SensorAggregator.aggregate(input.readings)
        // The temperature is still critical when macOS owns the fans.
        let safetyDecision = safetyPolicy.evaluate(aggregates: aggregates)

        let isEmergency: Bool
        if case .emergencyMax = safetyDecision {
            isEmergency = true
        } else {
            isEmergency = false
        }

        // Use the raw die reading on entry. A 3 °C gap prevents repeated handoffs
        // around 70 °C. Missing samples during cooling follow SafetyPolicy below.
        let silentThreshold = stabilizers.isEmpty ? ThermalProfile.silentStartCelsius : ThermalProfile.silentReleaseCelsius
        if cfg.isAutomaticOnly || (profile == .silent && !isEmergency &&
            (aggregates.primaryDie ?? smoother.value ?? 0) < silentThreshold) {
            stabilizers.removeAll()
            smoother.reset()
            return ControlEvaluation(
                action: .releaseToAutomatic(reason: .silentProfile),
                aggregates: aggregates,
                smoothedPrimaryCelsius: aggregates.primaryDie,
                rateCelsiusPerSec: 0.0,
                curveFraction: 0.0,
                loadFloorFraction: 0.0,
                rateBoostFraction: 0.0,
                combinedFraction: 0.0,
                safetyDecision: safetyDecision
            )
        }

        if case .sensorFaultFallbackToAuto(let misses) = safetyDecision {
            stabilizers.removeAll()
            if profile == .silent { smoother.reset() }
            return ControlEvaluation(
                action: .releaseToAutomatic(reason: .sensorFault(consecutiveMisses: misses)),
                aggregates: aggregates,
                smoothedPrimaryCelsius: smoother.value,
                rateCelsiusPerSec: rateEstimator.currentRateCelsiusPerSec,
                curveFraction: 0.0,
                loadFloorFraction: 0.0,
                rateBoostFraction: 0.0,
                combinedFraction: 0.0,
                safetyDecision: safetyDecision
            )
        }

        // 2. Smooth primary die temperature + estimate dT/dt + evaluate load feedforward
        let smoothedTemp: Double?
        let rateBoost: Double
        if let rawPrimary = aggregates.primaryDie {
            smoothedTemp = smoother.update(rawCelsius: rawPrimary, dt: input.dt)
            rateBoost = rateEstimator.update(rawCelsius: rawPrimary, dt: input.dt)
        } else {
            // Brief 1–2 tick miss before safety fallback: hold previous smoothed temp, zero new rate boost.
            smoothedTemp = smoother.value
            rateBoost = 0.0
        }

        let loadFloor = loadFeedforward.update(load: input.load, dt: input.dt)
        let curveFraction = smoothedTemp.map { cfg.curve.evaluate(celsius: $0) } ?? 0.0

        // Hybrid proactive formula: max(Curve(T), LoadFloor(CPU%, GPU%), Curve(T) + RateBoost(dT/dt))
        let combinedFraction: Double
        if isEmergency {
            combinedFraction = 1.0
        } else {
            combinedFraction = min(
                1.0,
                max(
                    curveFraction,
                    loadFloor,
                    min(1.0, curveFraction + rateBoost)
                )
            )
        }

        // 3. Map normalized fraction to each fan's [minRPM, maxRPM] and run per-fan stabilizer
        var targets: [Int: Double] = [:]
        var anyChanged = false

        for fan in input.fans {
            var stabilizer = stabilizers[fan.index] ?? FanTargetStabilizer(config: cfg.stabilizer)
            let desiredRPM = fan.minRPM + combinedFraction * max(0.0, fan.maxRPM - fan.minRPM)
            let stabilized = stabilizer.update(
                desiredRPM: desiredRPM,
                minRPM: fan.minRPM,
                maxRPM: fan.maxRPM,
                dt: input.dt,
                emergencyBypass: isEmergency || (profile == .silent && combinedFraction == 1.0)
            )
            stabilizers[fan.index] = stabilizer
            targets[fan.index] = stabilized.targetRPM
            if stabilized.didChange {
                anyChanged = true
            }
        }

        return ControlEvaluation(
            action: .applyTargets(targets: targets, shouldWrite: anyChanged, isEmergency: isEmergency),
            aggregates: aggregates,
            smoothedPrimaryCelsius: smoothedTemp,
            rateCelsiusPerSec: rateEstimator.currentRateCelsiusPerSec,
            curveFraction: curveFraction,
            loadFloorFraction: loadFloor,
            rateBoostFraction: rateBoost,
            combinedFraction: combinedFraction,
            safetyDecision: safetyDecision
        )
    }
}
