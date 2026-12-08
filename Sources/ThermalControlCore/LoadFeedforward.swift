import Foundation
import LoadSampler

/// Proactive load feedforward controller.
/// Ignores brief spikes (e.g. 1–3s browser/Spotlight bursts) by requiring load to exceed
/// the threshold for `sustainSeconds` (default 4.0s) before engaging a proactive fan speed floor.
public struct LoadFeedforward: Sendable, Equatable {
    public struct Config: Sendable, Equatable {
        public let enabled: Bool
        /// CPU utilization % threshold to start sustain timer.
        public let cpuThresholdPercent: Double
        /// GPU utilization % threshold to start sustain timer.
        public let gpuThresholdPercent: Double
        /// Hysteresis below threshold (%) before disengaging once active.
        public let releaseHysteresisPercent: Double
        /// Duration (seconds) load must remain above threshold before engaging.
        public let sustainSeconds: Double
        /// Fan speed fraction when load is at threshold (once sustained).
        public let minFloorFraction: Double
        /// Fan speed fraction when load reaches 100% (once sustained).
        public let maxFloorFraction: Double

        public init(
            enabled: Bool = true,
            cpuThresholdPercent: Double = 60.0,
            gpuThresholdPercent: Double = 60.0,
            releaseHysteresisPercent: Double = 10.0,
            sustainSeconds: Double = 4.0,
            minFloorFraction: Double = 0.35,
            maxFloorFraction: Double = 0.55
        ) {
            self.enabled = enabled
            self.cpuThresholdPercent = min(100.0, max(0.0, cpuThresholdPercent))
            self.gpuThresholdPercent = min(100.0, max(0.0, gpuThresholdPercent))
            self.releaseHysteresisPercent = max(0.0, releaseHysteresisPercent)
            self.sustainSeconds = max(0.0, sustainSeconds)
            self.minFloorFraction = min(1.0, max(0.0, minFloorFraction))
            self.maxFloorFraction = min(1.0, max(self.minFloorFraction, maxFloorFraction))
        }

        public static let disabled = Config(enabled: false)
    }

    public let config: Config
    public private(set) var sustainedSeconds: Double = 0.0
    public private(set) var isEngaged: Bool = false

    public init(config: Config = Config()) {
        self.config = config
    }

    public mutating func reset() {
        sustainedSeconds = 0.0
        isEngaged = false
    }

    /// Evaluates the proactive load floor fraction (`0.0...1.0`) for the current load snapshot and elapsed `dt`.
    public mutating func update(load: SystemLoadSnapshot, dt: Double) -> Double {
        guard config.enabled else {
            reset()
            return 0.0
        }

        let safeDt = max(0.0, dt)
        let cpuVal = load.cpuPercent ?? 0.0
        let gpuVal = load.gpuPercent ?? 0.0

        // Compute normalized excess above respective thresholds (0.0 at threshold, 1.0 at 100%).
        let cpuAbove = cpuVal >= config.cpuThresholdPercent
        let gpuAbove = gpuVal >= config.gpuThresholdPercent
        let anyAbove = cpuAbove || gpuAbove

        let cpuRelease = max(0.0, config.cpuThresholdPercent - config.releaseHysteresisPercent)
        let gpuRelease = max(0.0, config.gpuThresholdPercent - config.releaseHysteresisPercent)
        let anyAboveRelease = (cpuVal >= cpuRelease) || (gpuVal >= gpuRelease)

        if anyAbove {
            sustainedSeconds += safeDt
            if sustainedSeconds >= config.sustainSeconds {
                isEngaged = true
            }
        } else if isEngaged && anyAboveRelease {
            // Inside hysteresis band: hold minimum floor without resetting engagement.
            return config.minFloorFraction
        } else {
            sustainedSeconds = 0.0
            isEngaged = false
            return 0.0
        }

        guard isEngaged else {
            return 0.0
        }

        let cpuProgress = normalizedProgress(value: cpuVal, threshold: config.cpuThresholdPercent)
        let gpuProgress = normalizedProgress(value: gpuVal, threshold: config.gpuThresholdPercent)
        let progress = max(cpuProgress, gpuProgress)

        return config.minFloorFraction + progress * (config.maxFloorFraction - config.minFloorFraction)
    }

    private func normalizedProgress(value: Double, threshold: Double) -> Double {
        guard value >= threshold else { return 0.0 }
        let span = max(1.0, 100.0 - threshold)
        return min(1.0, max(0.0, (value - threshold) / span))
    }
}
