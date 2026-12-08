import Foundation

/// Estimates temperature rate of rise (`dT/dt` in °C/s) and computes a proactive
/// fan speed boost fraction when temperature climbs rapidly before reaching peak thresholds.
public struct ThermalRateEstimator: Sendable, Equatable {
    public struct Config: Sendable, Equatable {
        /// Minimum positive rise rate (°C/s) before any boost is applied.
        public let thresholdCelsiusPerSec: Double
        /// Rise rate (°C/s) at which `maxBoostFraction` is reached.
        public let fullBoostRateCelsiusPerSec: Double
        /// Maximum additive fan speed fraction (0.0...1.0) contributed by `dT/dt`.
        public let maxBoostFraction: Double
        /// Light EMA time constant (seconds) on the derivative to reject single-tick noise.
        public let rateSmoothingTau: Double
        /// Minimum die temperature (°C) required before `dT/dt` boost can engage.
        /// Prevents brief single-core blips on cool Apple Silicon dies (e.g. 48 → 55 °C) from revving fans.
        public let minActiveCelsius: Double

        public init(
            thresholdCelsiusPerSec: Double = 2.5,
            fullBoostRateCelsiusPerSec: Double = 6.0,
            maxBoostFraction: Double = 0.25,
            rateSmoothingTau: Double = 1.0,
            minActiveCelsius: Double = 0.0
        ) {
            self.thresholdCelsiusPerSec = max(0.0, thresholdCelsiusPerSec)
            self.fullBoostRateCelsiusPerSec = max(self.thresholdCelsiusPerSec + 0.1, fullBoostRateCelsiusPerSec)
            self.maxBoostFraction = min(1.0, max(0.0, maxBoostFraction))
            self.rateSmoothingTau = max(0.0, rateSmoothingTau)
            self.minActiveCelsius = minActiveCelsius
        }

        public static let disabled = Config(
            thresholdCelsiusPerSec: 100.0,
            fullBoostRateCelsiusPerSec: 101.0,
            maxBoostFraction: 0.0,
            rateSmoothingTau: 0.0
        )
    }

    public let config: Config
    private var previousCelsius: Double?
    public private(set) var currentRateCelsiusPerSec: Double = 0.0

    public init(config: Config = Config()) {
        self.config = config
    }

    public mutating func reset() {
        previousCelsius = nil
        currentRateCelsiusPerSec = 0.0
    }

    /// Updates `dT/dt` and returns the additive fan speed boost fraction in `0.0...config.maxBoostFraction`.
    public mutating func update(rawCelsius: Double, dt: Double) -> Double {
        guard rawCelsius.isFinite else { return 0.0 }
        defer { previousCelsius = rawCelsius }

        guard let prev = previousCelsius, dt > 0.0 else {
            currentRateCelsiusPerSec = 0.0
            return 0.0
        }

        let instantRate = (rawCelsius - prev) / dt
        if config.rateSmoothingTau <= 0.0 {
            currentRateCelsiusPerSec = instantRate
        } else {
            let alpha = 1.0 - exp(-dt / config.rateSmoothingTau)
            currentRateCelsiusPerSec += alpha * (instantRate - currentRateCelsiusPerSec)
        }

        guard config.maxBoostFraction > 0.0,
              rawCelsius >= config.minActiveCelsius,
              currentRateCelsiusPerSec >= config.thresholdCelsiusPerSec else {
            return 0.0
        }

        let span = config.fullBoostRateCelsiusPerSec - config.thresholdCelsiusPerSec
        let normalized = min(1.0, max(0.0, (currentRateCelsiusPerSec - config.thresholdCelsiusPerSec) / span))
        return normalized * config.maxBoostFraction
    }
}
