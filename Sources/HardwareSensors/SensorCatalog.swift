import Darwin
import Foundation

/// Static + pattern-based catalog mapping Apple Silicon (M1–M6) and Intel SMC temperature keys
/// to human-readable names and categories.
public enum SensorCatalog: Sendable {
    public struct Descriptor: Sendable, Hashable {
        public let name: String
        public let category: SensorCategory

        public init(name: String, category: SensorCategory) {
            self.name = name
            self.category = category
        }
    }

    /// Detects whether the current host is an Apple M4 family Mac (where `Tp*`/`Te*`
    /// keys appear in triplets/quads with non-core hotspot/offset registers reading +15–20 °C higher).
    public static let isCurrentHostAppleM4: Bool = {
        var size: size_t = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else {
            return false
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else {
            return false
        }
        let brand = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return brand.contains("Apple M4")
    }()

    /// Verified Apple M4 per-core P-Core temperature keys (excluding +15–20 °C non-core hotspot keys
    /// such as `Tp02`/`Tp06`/`Tp0A`/`Tp0W`/`Tp0Z`/`Tp0f`/`Tp3P`/`Tp3X`).
    public static let m4PerformanceCoreKeys: Set<String> = [
        "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"
    ]

    /// Verified Apple M4 per-core E-Core temperature keys (excluding non-core hotspot keys
    /// such as `Te06`/`Te0A`/`Te0I`/`Te0T`/`Te0V`).
    public static let m4EfficiencyCoreKeys: Set<String> = [
        "Te05", "Te09", "Te0H", "Te0S"
    ]

    /// SoC-level hotspot keys that should not inflate the CPU core temperature readout.
    public static let socHotspotKeys: Set<String> = [
        "TCDX", "TCMb"
    ]

    /// Keys known to report bogus/constant calibration values and should be excluded.
    private static let excludedKeys: Set<String> = [
        "TCMz", "Ta0?", "tcal"
    ]

    /// Keys that can collide with battery gas gauge sensors on certain M3/M4/M5 laptops.
    public static let batteryCollisionCandidates: Set<String> = [
        "TG0B", "TG0H", "TG0V", "TG1B", "TG2B"
    ]

    /// Well-known M1–M6 & Intel SMC temperature keys.
    private static let knownKeys: [String: Descriptor] = [
        // Apple Silicon CPU Performance Cores (M1–M6)
        "Tp01": Descriptor(name: "CPU P-Core 1", category: .cpuP),
        "Tp05": Descriptor(name: "CPU P-Core 2", category: .cpuP),
        "Tp09": Descriptor(name: "CPU P-Core 3", category: .cpuP),
        "Tp0D": Descriptor(name: "CPU P-Core 4", category: .cpuP),
        "Tp0H": Descriptor(name: "CPU P-Core 5", category: .cpuP),
        "Tp0L": Descriptor(name: "CPU P-Core 6", category: .cpuP),
        "Tp0P": Descriptor(name: "CPU P-Core 7", category: .cpuP),
        "Tp0T": Descriptor(name: "CPU P-Core 8", category: .cpuP),
        "Tp0X": Descriptor(name: "CPU P-Core 9", category: .cpuP),
        "Tp0b": Descriptor(name: "CPU P-Core 10", category: .cpuP),
        "Tp0f": Descriptor(name: "CPU P-Core 11", category: .cpuP),
        "Tp0j": Descriptor(name: "CPU P-Core 12", category: .cpuP),
        "Tp0n": Descriptor(name: "CPU P-Core 13", category: .cpuP),
        "Tp0r": Descriptor(name: "CPU P-Core 14", category: .cpuP),
        "Tp1h": Descriptor(name: "CPU P-Core Cluster 1", category: .cpuP),
        "Tp1t": Descriptor(name: "CPU P-Core Cluster 2", category: .cpuP),
        "Tp1p": Descriptor(name: "CPU P-Core Cluster 3", category: .cpuP),
        "Tp1l": Descriptor(name: "CPU P-Core Cluster 4", category: .cpuP),

        // Apple Silicon CPU Efficiency Cores (M1–M6)
        "Te05": Descriptor(name: "CPU E-Core 1", category: .cpuE),
        "Te09": Descriptor(name: "CPU E-Core 2", category: .cpuE),
        "Te0H": Descriptor(name: "CPU E-Core 3", category: .cpuE),
        "Te0L": Descriptor(name: "CPU E-Core 4", category: .cpuE),
        "Te0P": Descriptor(name: "CPU E-Core 5", category: .cpuE),
        "Te0S": Descriptor(name: "CPU E-Core 6", category: .cpuE),
        "Te0T": Descriptor(name: "CPU E-Core 7", category: .cpuE),
        "Te04": Descriptor(name: "CPU E-Core Cluster", category: .cpuE),

        // Apple Silicon GPU (M1–M6)
        "Tg05": Descriptor(name: "GPU Core 1", category: .gpu),
        "Tg0D": Descriptor(name: "GPU Core 2", category: .gpu),
        "Tg0L": Descriptor(name: "GPU Core 3", category: .gpu),
        "Tg0P": Descriptor(name: "GPU Core 4", category: .gpu),
        "Tg0T": Descriptor(name: "GPU Core 5", category: .gpu),
        "Tg0f": Descriptor(name: "GPU Die 1", category: .gpu),
        "Tg0j": Descriptor(name: "GPU Die 2", category: .gpu),
        "Tg1b": Descriptor(name: "GPU Die 3", category: .gpu),
        "Tg1f": Descriptor(name: "GPU Die 4", category: .gpu),
        "Tg1j": Descriptor(name: "GPU Die 5", category: .gpu),
        "Tg04": Descriptor(name: "GPU Cluster 1", category: .gpu),
        "Tg0C": Descriptor(name: "GPU Cluster 2", category: .gpu),

        // Apple Silicon Memory / SoC / System
        "Tm0P": Descriptor(name: "Memory / SoC Proximity", category: .memory),
        "Tm0p": Descriptor(name: "Memory / SoC", category: .memory),
        "Tm1p": Descriptor(name: "Memory Bank 1", category: .memory),
        "Tm2p": Descriptor(name: "Memory Bank 2", category: .memory),
        "TR0Z": Descriptor(name: "SoC Thermal Zone", category: .memory),

        // Storage / NAND
        "TH0a": Descriptor(name: "NAND Storage A", category: .storage),
        "TH0b": Descriptor(name: "NAND Storage B", category: .storage),
        "TH0c": Descriptor(name: "NAND Storage C", category: .storage),
        "TH0x": Descriptor(name: "NAND Controller", category: .storage),
        "TH0A": Descriptor(name: "SSD Proximity A", category: .storage),
        "TH0B": Descriptor(name: "SSD Proximity B", category: .storage),

        // Battery
        "TB0T": Descriptor(name: "Battery Pack", category: .battery),
        "TB1T": Descriptor(name: "Battery Cell 1", category: .battery),
        "TB2T": Descriptor(name: "Battery Cell 2", category: .battery),

        // Ambient / Airflow / Wireless / Power
        "TaLC": Descriptor(name: "Airflow Left", category: .ambient),
        "TaRC": Descriptor(name: "Airflow Right", category: .ambient),
        "TaLP": Descriptor(name: "Airflow Left Proximity", category: .ambient),
        "TaRP": Descriptor(name: "Airflow Right Proximity", category: .ambient),
        "TA0P": Descriptor(name: "Ambient", category: .ambient),
        "TW0P": Descriptor(name: "Wireless Module", category: .other),
        "Ts0P": Descriptor(name: "Palm Rest / Enclosure", category: .ambient),
        "Ts0S": Descriptor(name: "System Skin", category: .ambient),
        "Ts1P": Descriptor(name: "Enclosure 2", category: .ambient),
        "Ts1S": Descriptor(name: "System Skin 2", category: .ambient),
        "TPCD": Descriptor(name: "Platform Controller Hub", category: .power),
        "Tp0C": Descriptor(name: "Power Supply", category: .power),

        // Intel CPU / GPU
        "TC0P": Descriptor(name: "CPU Proximity", category: .cpu),
        "TC0D": Descriptor(name: "CPU Die", category: .cpu),
        "TC0E": Descriptor(name: "CPU Package E", category: .cpu),
        "TC0F": Descriptor(name: "CPU Package F", category: .cpu),
        "TC0H": Descriptor(name: "CPU Heatsink", category: .cpu),
        "TC0c": Descriptor(name: "CPU Core 0", category: .cpu),
        "TC1c": Descriptor(name: "CPU Core 1", category: .cpu),
        "TG0D": Descriptor(name: "GPU Die", category: .gpu),
        "TG0P": Descriptor(name: "GPU Proximity", category: .gpu),
    ]

    public static func isExcluded(key: String) -> Bool {
        if excludedKeys.contains(key) { return true }
        // Exclude bogus Ta0? keys (4-char keys starting with "Ta0")
        if key.hasPrefix("Ta0") { return true }
        return false
    }

    /// Resolves a key's human-readable descriptor, applying battery-collision and M4 core-key filtering.
    public static func descriptor(
        for key: String,
        treatBatteryCollisionKeysAsBattery: Bool,
        isAppleM4: Bool = SensorCatalog.isCurrentHostAppleM4
    ) -> Descriptor {
        if treatBatteryCollisionKeysAsBattery && batteryCollisionCandidates.contains(key) {
            return Descriptor(name: "Battery Gas Gauge (\(key))", category: .battery)
        }

        // SoC-level hotspot keys (`TCDX`, `TCMb`) are not individual CPU cores.
        if socHotspotKeys.contains(key) {
            return Descriptor(name: "SoC Hotspot (\(key))", category: .memory)
        }

        // On Apple M4, only the verified per-core `Tp*`/`Te*` keys represent actual CPU core
        // temperatures; sibling hotspot/offset keys (`Tp02`, `Tp0f`, `Tp3X`, `Te06`, etc.)
        // read +15–20 °C above actual die temp at idle and must not hijack CPU telemetry/curves.
        if isAppleM4 {
            if key.hasPrefix("Tp") && !m4PerformanceCoreKeys.contains(key) {
                return Descriptor(name: "P-Core Hotspot (\(key))", category: .other)
            }
            if key.hasPrefix("Te") && !m4EfficiencyCoreKeys.contains(key) {
                return Descriptor(name: "E-Core Hotspot (\(key))", category: .other)
            }
        }

        if let known = knownKeys[key] {
            return known
        }

        // Dynamic prefix classification for newly discovered M4/M5/M6 keys
        if key.hasPrefix("Tp") {
            return Descriptor(name: "CPU P-Core (\(key))", category: .cpuP)
        } else if key.hasPrefix("Te") {
            return Descriptor(name: "CPU E-Core (\(key))", category: .cpuE)
        } else if key.hasPrefix("Tc") || key.hasPrefix("TC") {
            return Descriptor(name: "CPU (\(key))", category: .cpu)
        } else if key.hasPrefix("Tg") || key.hasPrefix("TG") {
            return Descriptor(name: "GPU (\(key))", category: .gpu)
        } else if key.hasPrefix("Tm") || key.hasPrefix("TM") {
            return Descriptor(name: "Memory / SoC (\(key))", category: .memory)
        } else if key.hasPrefix("TH") || key.hasPrefix("Th") {
            return Descriptor(name: "SSD / NAND (\(key))", category: .storage)
        } else if key.hasPrefix("TB") || key.hasPrefix("Tb") {
            return Descriptor(name: "Battery (\(key))", category: .battery)
        } else if key.hasPrefix("Ta") || key.hasPrefix("TA") || key.hasPrefix("Ts") {
            return Descriptor(name: "Ambient / Skin (\(key))", category: .ambient)
        } else if key.hasPrefix("TP") || key.hasPrefix("TV") {
            return Descriptor(name: "Power / PMU (\(key))", category: .power)
        } else {
            return Descriptor(name: "Sensor \(key)", category: .other)
        }
    }
}
