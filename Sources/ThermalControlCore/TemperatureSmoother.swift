import Foundation

/// Asymmetric exponential moving average (EMA) temperature smoother.
/// Responds rapidly to rising temperatures (default `riseTau = 1.5s`) while
/// decaying gently on cooling (default `fallTau = 20.0s`) to prevent fan hunting.
public struct TemperatureSmoother: Sendable, Equatable {
    public let riseTimeConstant: Double
    public let fallTimeConstant: Double
    public private(set) var value: Double?

    public init(riseTimeConstant: Double = 1.5, fallTimeConstant: Double = 20.0) {
        self.riseTimeConstant = max(0.0, riseTimeConstant)
        self.fallTimeConstant = max(0.0, fallTimeConstant)
        self.value = nil
    }

    public mutating func reset() {
        value = nil
    }

    /// Updates the smoothed temperature with a new sample and elapsed interval `dt` (seconds).
    @discardableResult
    public mutating func update(rawCelsius: Double, dt: Double) -> Double {
        guard rawCelsius.isFinite else {
            return value ?? 0.0
        }
        guard let current = value else {
            value = rawCelsius
            return rawCelsius
        }

        let safeDt = max(0.0, dt)
        guard safeDt > 0.0 else {
            return current
        }

        let tau = rawCelsius >= current ? riseTimeConstant : fallTimeConstant
        let next: Double
        if tau <= 0.0 {
            next = rawCelsius
        } else {
            let alpha = 1.0 - exp(-safeDt / tau)
            next = current + alpha * (rawCelsius - current)
        }
        value = next
        return next
    }
}
