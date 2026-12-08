import CHardwarePrivate
import Foundation

/// A single raw reading from Apple's private IOHID temperature service.
public struct HIDTemperatureEntry: Sendable, Hashable {
    public let product: String
    public let celsius: Double?

    public init(product: String, celsius: Double?) {
        self.product = product
        self.celsius = celsius
    }
}

/// Abstraction over `IOHIDEventSystemClient` for hardware-free unit testing.
public protocol HIDTemperatureSource: Sendable {
    var isAvailable: Bool { get }
    func readEntries() -> [HIDTemperatureEntry]
}

/// Live IOHID reader backed by `CHardwarePrivate`'s `dlopen`/`dlsym` bridge.
public struct LiveHIDTemperatureSource: HIDTemperatureSource, Sendable {
    public init() {}

    public var isAvailable: Bool {
        hw_iohid_is_available()
    }

    public func readEntries() -> [HIDTemperatureEntry] {
        guard isAvailable else { return [] }

        let maxCount = 256
        var buffer = Array(repeating: HWHIDTemperatureReading(), count: maxCount)
        let count = buffer.withUnsafeMutableBufferPointer { ptr in
            hw_iohid_read_temperature_sensors(ptr.baseAddress, maxCount)
        }

        guard count > 0 else { return [] }

        var results: [HIDTemperatureEntry] = []
        results.reserveCapacity(count)

        for i in 0..<count {
            let item = buffer[i]
            let product = withUnsafeBytes(of: item.product) { raw -> String in
                let bytes = raw.prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !product.isEmpty else { continue }
            let temp: Double? = item.hasValidTemperature ? item.celsius : nil
            results.append(HIDTemperatureEntry(product: product, celsius: temp))
        }

        return results
    }
}

/// Analyzes IOHID temperature entries for:
/// 1. Battery gas-gauge presence (prevents `TG0B`/`TG0H`/`TG0V` battery keys from polluting GPU readings).
/// 2. Missing SSD / NAND temperature supplementation when SMC does not expose storage sensors.
public enum HIDTemperatureAnalyzer: Sendable {

    /// Returns true if IOHID exposes a battery / gas-gauge temperature sensor.
    public static func hasBatteryGasGauge(in entries: [HIDTemperatureEntry]) -> Bool {
        entries.contains { entry in
            let lower = entry.product.lowercased()
            return lower.contains("gas gauge") || lower.contains("battery")
        }
    }

    /// Extracts valid SSD / NAND temperature readings from IOHID, skipping `tcal` constants.
    public static func extractStorageReadings(from entries: [HIDTemperatureEntry]) -> [TemperatureReading] {
        var readings: [TemperatureReading] = []

        for entry in entries {
            let lower = entry.product.lowercased()
            if lower.contains("tcal") { continue }

            let isStorage = lower.contains("nand")
                || lower.contains("ssd")
                || lower.contains("nvme")
                || lower.contains("storage")
            guard isStorage, let celsius = entry.celsius else { continue }
            guard celsius.isFinite && celsius > 0.0 && celsius < 130.0 else { continue }

            readings.append(
                TemperatureReading(
                    id: "hid:\(entry.product)",
                    name: entry.product,
                    category: .storage,
                    source: .iohid,
                    celsius: celsius
                )
            )
        }

        return readings
    }
}
