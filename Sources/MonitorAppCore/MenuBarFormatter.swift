import Foundation

/// Formats compact menu bar status text and suppresses redundant updates
/// so `NSStatusItem.button?.title` is only touched when the rendered string actually changes.
public struct MenuBarFormatter: Sendable {
    private var lastTitle: String?

    public init() {}

    public static func format(
        primaryCelsius: Double?,
        cpuLoadPercent: Double?,
        gpuLoadPercent: Double?,
        primaryFanRPM: Double?,
        options: MenuBarDisplayOptions
    ) -> String {
        guard options.hasLiveMetrics else {
            return ""
        }

        var parts: [String] = []
        parts.reserveCapacity(4)

        if options.showTemperature {
            if let temp = primaryCelsius, temp.isFinite {
                parts.append("\(Int(temp.rounded()))°")
            } else {
                parts.append("--°")
            }
        }

        if options.showCPULoad {
            if let cpu = cpuLoadPercent, cpu.isFinite {
                parts.append("C\(Int(cpu.rounded()))%")
            } else {
                parts.append("C--%")
            }
        }

        if options.showGPULoad {
            if let gpu = gpuLoadPercent, gpu.isFinite {
                parts.append("G\(Int(gpu.rounded()))%")
            } else {
                parts.append("G--%")
            }
        }

        if options.showFanRPM {
            if let rpm = primaryFanRPM, rpm.isFinite {
                let rounded = Int((rpm / 10.0).rounded() * 10.0)
                parts.append("\(rounded)")
            } else {
                parts.append("--")
            }
        }

        return parts.joined(separator: " ")
    }

    /// Returns the new title if and only if it differs from the previously emitted title.
    public mutating func nextTitleIfChanged(
        primaryCelsius: Double?,
        cpuLoadPercent: Double?,
        gpuLoadPercent: Double?,
        primaryFanRPM: Double?,
        options: MenuBarDisplayOptions
    ) -> String? {
        let formatted = Self.format(
            primaryCelsius: primaryCelsius,
            cpuLoadPercent: cpuLoadPercent,
            gpuLoadPercent: gpuLoadPercent,
            primaryFanRPM: primaryFanRPM,
            options: options
        )
        if formatted == lastTitle {
            return nil
        }
        lastTitle = formatted
        return formatted
    }

    public mutating func reset() {
        lastTitle = nil
    }
}
