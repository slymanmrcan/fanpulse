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

        let selectedCount = [
            options.showTemperature,
            options.showCPULoad,
            options.showGPULoad,
            options.showFanRPM,
        ].filter { $0 }.count

        let tempText: String? = options.showTemperature ? {
            if let temp = primaryCelsius, temp.isFinite {
                return selectedCount == 1 ? "\(Int(temp.rounded()))°C" : "\(Int(temp.rounded()))°"
            }
            return selectedCount == 1 ? "--°C" : "--°"
        }() : nil

        let fanText: String? = options.showFanRPM ? {
            if let rpm = primaryFanRPM, rpm.isFinite {
                let compact = formatCompactRPM(rpm)
                return selectedCount == 1 ? "\(compact) RPM" : compact
            }
            return selectedCount == 1 ? "-- RPM" : "--"
        }() : nil

        let cpuText: String? = options.showCPULoad ? {
            if let cpu = cpuLoadPercent, cpu.isFinite {
                return selectedCount == 1 ? "CPU \(Int(cpu.rounded()))%" : "C\(Int(cpu.rounded()))%"
            }
            return selectedCount == 1 ? "CPU --%" : "C--%"
        }() : nil

        let gpuText: String? = options.showGPULoad ? {
            if let gpu = gpuLoadPercent, gpu.isFinite {
                return selectedCount == 1 ? "GPU \(Int(gpu.rounded()))%" : "G\(Int(gpu.rounded()))%"
            }
            return selectedCount == 1 ? "GPU --%" : "G--%"
        }() : nil

        // 1–2 metrics: clean single-line layout with subtle middot separator.
        if selectedCount <= 2 {
            let parts = [tempText, cpuText, gpuText, fanText].compactMap { $0 }
            return parts.joined(separator: " · ")
        }

        // 3–4 metrics: compact 2-row stacked layout (thermal/fan on top, loads on bottom)
        // so the menu bar item stays narrow instead of stretching across the bar.
        let topParts = [tempText, fanText].compactMap { $0 }
        let bottomParts = [cpuText, gpuText].compactMap { $0 }
        let topLine = topParts.joined(separator: " ")
        let bottomLine = bottomParts.joined(separator: " ")

        if !topLine.isEmpty && !bottomLine.isEmpty {
            return "\(topLine)\n\(bottomLine)"
        }
        return [topLine, bottomLine].first(where: { !$0.isEmpty }) ?? ""
    }

    private static func formatCompactRPM(_ rpm: Double) -> String {
        let clamped = max(0.0, rpm)
        if clamped >= 1000.0 {
            let tenths = (clamped / 100.0).rounded() / 10.0
            return String(format: "%.1fk", tenths)
        }
        let rounded = Int((clamped / 10.0).rounded() * 10.0)
        return "\(rounded)"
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
