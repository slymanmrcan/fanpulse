import Foundation
import HardwareSensors
import ThermalControlCore

/// Minimal temperature source used by `RootThermalFloor` inside the root daemon.
/// Allows deterministic, hardware-free unit testing and read-count verification (0 reads when idle).
public protocol ThermalFloorTemperatureSource: Sendable {
    func readCriticalMaxCelsius() -> Double?
}

/// Live production temperature source backed by `HardwareSensorReader` + `SensorAggregator`.
/// Reads the hottest valid primary die (CPU/GPU) temperature directly in-process via AppleSMC.
public final class LiveThermalFloorTemperatureSource: ThermalFloorTemperatureSource, Sendable {
    private let reader: HardwareSensorReader

    public init(reader: HardwareSensorReader) {
        self.reader = reader
    }

    public func readCriticalMaxCelsius() -> Double? {
        guard let readings = try? reader.readTemperatures(lightweight: true) else {
            return nil
        }
        let aggregates = SensorAggregator.aggregate(readings)
        return aggregates.primaryDie
    }
}

/// Action returned by `RootThermalFloor.evaluate(hasActiveHold:)`.
public enum ThermalFloorAction: Sendable, Equatable {
    /// No active hold and no active override — 0 SMC reads performed.
    case idleSkipped
    /// Temperature is within safe limits; maintain current state.
    case nominal(maxCelsius: Double?)
    /// Temperature reached >= trigger threshold (95 °C); immediately force all fans to 100% Max RPM.
    case engageEmergencyMax(maxCelsius: Double)
    /// Override remains active while temperature stays >= release threshold (90 °C).
    case maintainEmergencyMax(maxCelsius: Double?)
    /// Temperature dropped below release threshold (< 90 °C); exit override and restore client hold or auto.
    case clearEmergency(maxCelsius: Double)
    /// Primary die sensors failed for `>= maxConsecutiveMissingTicks`; clear override and hand fans back to macOS Auto.
    case sensorFaultFallbackToAuto(consecutiveMisses: Int)
}

/// Independent root-side thermal safety floor (`macfanpro` model):
/// - Performs **0 SMC reads** when there is no active manual hold and no active override.
/// - While a hold is active, triggers emergency 100% Max RPM at `>= 95 °C` (even if the GUI is frozen
///   or sent dangerously low RPMs), and clears with hysteresis at `< 90 °C`.
/// - If primary die sensors fail to read for `maxConsecutiveMissingTicks` (default 3), releases control
///   to macOS automatic instead of latching at 100% Max RPM indefinitely.
public struct RootThermalFloor: Sendable {
    public struct Config: Sendable, Equatable {
        public let triggerCelsius: Double
        public let releaseCelsius: Double
        public let checkIntervalSeconds: Double
        public let maxConsecutiveMissingTicks: Int

        public init(
            triggerCelsius: Double = 95.0,
            releaseCelsius: Double = 90.0,
            checkIntervalSeconds: Double = 1.0,
            maxConsecutiveMissingTicks: Int = 3
        ) {
            self.triggerCelsius = triggerCelsius
            self.releaseCelsius = min(triggerCelsius, releaseCelsius)
            self.checkIntervalSeconds = max(0.1, checkIntervalSeconds)
            self.maxConsecutiveMissingTicks = max(1, maxConsecutiveMissingTicks)
        }
    }

    public let config: Config
    public private(set) var isOverrideActive: Bool = false
    public private(set) var lastObservedCelsius: Double?
    public private(set) var consecutiveMissingTicks: Int = 0

    public init(config: Config = Config()) {
        self.config = config
    }

    public mutating func reset() {
        isOverrideActive = false
        lastObservedCelsius = nil
        consecutiveMissingTicks = 0
    }

    /// Evaluates thermal safety.
    /// IMPORTANT: If `hasActiveHold == false && !isOverrideActive`, returns `.idleSkipped`
    /// without invoking `source.readCriticalMaxCelsius()` (guaranteeing 0 SMC reads when idle).
    public mutating func evaluate(
        hasActiveHold: Bool,
        source: any ThermalFloorTemperatureSource
    ) -> ThermalFloorAction {
        guard hasActiveHold || isOverrideActive else {
            lastObservedCelsius = nil
            consecutiveMissingTicks = 0
            return .idleSkipped
        }

        let currentTemp = source.readCriticalMaxCelsius()
        return evaluate(hasActiveHold: hasActiveHold, currentTemp: currentTemp)
    }

    /// Evaluates thermal safety using a pre-sampled temperature reading (allowing callers to
    /// perform SMC I/O outside state locks).
    public mutating func evaluate(
        hasActiveHold: Bool,
        currentTemp: Double?
    ) -> ThermalFloorAction {
        guard hasActiveHold || isOverrideActive else {
            lastObservedCelsius = nil
            consecutiveMissingTicks = 0
            return .idleSkipped
        }

        lastObservedCelsius = currentTemp

        guard let temp = currentTemp, temp.isFinite else {
            consecutiveMissingTicks += 1
            if consecutiveMissingTicks >= config.maxConsecutiveMissingTicks {
                isOverrideActive = false
                return .sensorFaultFallbackToAuto(consecutiveMisses: consecutiveMissingTicks)
            }
            return isOverrideActive ? .maintainEmergencyMax(maxCelsius: nil) : .nominal(maxCelsius: nil)
        }

        consecutiveMissingTicks = 0

        if !isOverrideActive {
            if temp >= config.triggerCelsius {
                isOverrideActive = true
                return .engageEmergencyMax(maxCelsius: temp)
            }
            return .nominal(maxCelsius: temp)
        } else {
            if temp < config.releaseCelsius {
                isOverrideActive = false
                return .clearEmergency(maxCelsius: temp)
            }
            return .maintainEmergencyMax(maxCelsius: temp)
        }
    }
}
