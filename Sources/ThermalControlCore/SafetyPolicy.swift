import Foundation

/// Reason an emergency 100% Max RPM override was triggered.
public enum SafetyEmergencyReason: String, Sendable, Equatable, Hashable {
    case dieCritical = "CPU/GPU critical temperature"
    case batteryCritical = "Battery critical temperature"
    case storageCritical = "SSD/NAND critical temperature"
}

/// Output of `SafetyPolicy.evaluate(aggregates:)`.
public enum SafetyDecision: Sendable, Equatable {
    case normal
    /// Immediately force all fans to 100% Max RPM, bypassing `FanTargetStabilizer`.
    case emergencyMax(reasons: [SafetyEmergencyReason])
    /// Primary thermal sensors missing for >= `maxConsecutiveMissingTicks`; release control to macOS automatic.
    case sensorFaultFallbackToAuto(consecutiveMisses: Int)
}

/// Thermal safety supervisor with hysteresis and sensor-loss fallback:
/// - CPU/GPU >= 95 °C → emergency Max RPM (clears at < 90 °C)
/// - Battery >= 55 °C → emergency Max RPM (clears at < 50 °C)
/// - SSD/Storage >= 75 °C → emergency Max RPM (clears at < 70 °C)
/// - Missing primary die sensors for 3 consecutive ticks → fallback to macOS automatic control.
public struct SafetyPolicy: Sendable, Equatable {
    public struct Config: Sendable, Equatable {
        public let dieTriggerCelsius: Double
        public let dieReleaseCelsius: Double
        public let batteryTriggerCelsius: Double
        public let batteryReleaseCelsius: Double
        public let storageTriggerCelsius: Double
        public let storageReleaseCelsius: Double
        public let maxConsecutiveMissingTicks: Int

        public init(
            dieTriggerCelsius: Double = 95.0,
            dieReleaseCelsius: Double = 90.0,
            batteryTriggerCelsius: Double = 55.0,
            batteryReleaseCelsius: Double = 50.0,
            storageTriggerCelsius: Double = 75.0,
            storageReleaseCelsius: Double = 70.0,
            maxConsecutiveMissingTicks: Int = 3
        ) {
            self.dieTriggerCelsius = dieTriggerCelsius
            self.dieReleaseCelsius = min(dieTriggerCelsius, dieReleaseCelsius)
            self.batteryTriggerCelsius = batteryTriggerCelsius
            self.batteryReleaseCelsius = min(batteryTriggerCelsius, batteryReleaseCelsius)
            self.storageTriggerCelsius = storageTriggerCelsius
            self.storageReleaseCelsius = min(storageTriggerCelsius, storageReleaseCelsius)
            self.maxConsecutiveMissingTicks = max(1, maxConsecutiveMissingTicks)
        }
    }

    public let config: Config
    public private(set) var activeEmergencies: Set<SafetyEmergencyReason> = []
    public private(set) var consecutiveMissingPrimaryTicks: Int = 0
    public private(set) var consecutiveMissingBatteryTicks: Int = 0
    public private(set) var consecutiveMissingStorageTicks: Int = 0

    public init(config: Config = Config()) {
        self.config = config
    }

    public mutating func reset() {
        activeEmergencies.removeAll()
        consecutiveMissingPrimaryTicks = 0
        consecutiveMissingBatteryTicks = 0
        consecutiveMissingStorageTicks = 0
    }

    public mutating func evaluate(aggregates: ThermalAggregates) -> SafetyDecision {
        // 1. Track sensor presence across primary die and secondary domains
        if let primary = aggregates.primaryDie, primary.isFinite {
            consecutiveMissingPrimaryTicks = 0
        } else {
            consecutiveMissingPrimaryTicks += 1
        }

        if let battery = aggregates.battery, battery.isFinite {
            consecutiveMissingBatteryTicks = 0
        } else {
            consecutiveMissingBatteryTicks += 1
            if consecutiveMissingBatteryTicks >= config.maxConsecutiveMissingTicks {
                activeEmergencies.remove(.batteryCritical)
            }
        }

        if let storage = aggregates.storage, storage.isFinite {
            consecutiveMissingStorageTicks = 0
        } else {
            consecutiveMissingStorageTicks += 1
            if consecutiveMissingStorageTicks >= config.maxConsecutiveMissingTicks {
                activeEmergencies.remove(.storageCritical)
            }
        }

        // 2. Evaluate emergency thresholds with hysteresis
        updateLatch(
            reason: .dieCritical,
            temperature: aggregates.primaryDie,
            trigger: config.dieTriggerCelsius,
            release: config.dieReleaseCelsius
        )
        updateLatch(
            reason: .batteryCritical,
            temperature: aggregates.battery,
            trigger: config.batteryTriggerCelsius,
            release: config.batteryReleaseCelsius
        )
        updateLatch(
            reason: .storageCritical,
            temperature: aggregates.storage,
            trigger: config.storageTriggerCelsius,
            release: config.storageReleaseCelsius
        )

        // 3. Sensor loss fallback takes effect once primary die sensors are lost for N consecutive ticks,
        //    unless a secondary domain (battery/storage) is actively in thermal emergency.
        if consecutiveMissingPrimaryTicks >= config.maxConsecutiveMissingTicks {
            activeEmergencies.remove(.dieCritical)
            if !activeEmergencies.isEmpty {
                return .emergencyMax(reasons: sortedReasons())
            }
            return .sensorFaultFallbackToAuto(consecutiveMisses: consecutiveMissingPrimaryTicks)
        }

        if !activeEmergencies.isEmpty {
            return .emergencyMax(reasons: sortedReasons())
        }

        return .normal
    }

    private mutating func updateLatch(
        reason: SafetyEmergencyReason,
        temperature: Double?,
        trigger: Double,
        release: Double
    ) {
        guard let temp = temperature, temp.isFinite else {
            return
        }
        if temp >= trigger {
            activeEmergencies.insert(reason)
        } else if temp < release {
            activeEmergencies.remove(reason)
        }
    }

    private func sortedReasons() -> [SafetyEmergencyReason] {
        let order: [SafetyEmergencyReason] = [.dieCritical, .batteryCritical, .storageCritical]
        return order.filter { activeEmergencies.contains($0) }
    }
}
