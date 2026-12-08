import Foundation
import Synchronization

/// Filters noisy and power-gated sensor readings:
/// - Die sensors (`cpuP`, `cpuE`, `cpu`, `gpu`): rejects `< 10 °C` (M4 power-gated placeholders) or `> 130 °C`.
/// - Non-die sensors: rejects `<= 0 °C` or `> 130 °C`.
/// - Holds last valid value for up to `maxStaleTicks` (default 5); if still invalid, drops it so
///   group aggregation naturally falls back to the hottest healthy sensor (fail-hot).
public final class TemperatureSampleFilter: Sendable {
    private struct LastValid: Sendable {
        var celsius: Double
        var staleCount: Int
    }

    private let maxStaleTicks: Int
    private let history = Mutex<[String: LastValid]>([:])

    public init(maxStaleTicks: Int = 5) {
        self.maxStaleTicks = max(0, maxStaleTicks)
    }

    public func reset() {
        history.withLock { $0.removeAll() }
    }

    public func isPlausible(celsius: Double, category: SensorCategory) -> Bool {
        guard celsius.isFinite else { return false }
        if category.isDieSensor {
            return celsius >= 10.0 && celsius <= 130.0
        } else {
            return celsius > 0.0 && celsius <= 130.0
        }
    }

    /// Filters a single raw sample, returning a validated temperature or `nil` if rejected and stale budget exhausted.
    public func filter(id: String, category: SensorCategory, rawCelsius: Double?) -> Double? {
        if let raw = rawCelsius, isPlausible(celsius: raw, category: category) {
            history.withLock { map in
                map[id] = LastValid(celsius: raw, staleCount: 0)
            }
            return raw
        }

        return history.withLock { map in
            guard var last = map[id] else {
                return nil
            }
            last.staleCount += 1
            if last.staleCount <= maxStaleTicks {
                map[id] = last
                return last.celsius
            } else {
                map.removeValue(forKey: id)
                return nil
            }
        }
    }

    /// Computes fail-hot (maximum) aggregates per category from filtered readings.
    public static func categoryMaxAggregates(from readings: [TemperatureReading]) -> [SensorCategory: Double] {
        var result: [SensorCategory: Double] = [:]
        for reading in readings {
            if let existing = result[reading.category] {
                if reading.celsius > existing {
                    result[reading.category] = reading.celsius
                }
            } else {
                result[reading.category] = reading.celsius
            }
        }
        return result
    }
}
