import Foundation

/// Logical thermal sensor category.
public enum SensorCategory: String, Sendable, Hashable, CaseIterable, Comparable {
    case cpuP = "CPU (P-Core)"
    case cpuE = "CPU (E-Core)"
    case cpu = "CPU"
    case gpu = "GPU"
    case memory = "Memory / SoC"
    case storage = "SSD / NAND"
    case battery = "Battery"
    case ambient = "Ambient / Airflow"
    case power = "Power / PMU"
    case other = "Other"

    public var isDieSensor: Bool {
        switch self {
        case .cpuP, .cpuE, .cpu, .gpu:
            return true
        case .memory, .storage, .battery, .ambient, .power, .other:
            return false
        }
    }

    public static func < (lhs: SensorCategory, rhs: SensorCategory) -> Bool {
        let order = Self.allCases
        let l = order.firstIndex(of: lhs) ?? order.count
        let r = order.firstIndex(of: rhs) ?? order.count
        return l < r
    }
}

/// Origin of a temperature sample.
public enum SensorSource: String, Sendable, Hashable {
    case smc = "SMC"
    case iohid = "IOHID"
}

/// A validated temperature reading from SMC or IOHID.
public struct TemperatureReading: Sendable, Hashable {
    public let id: String
    public let name: String
    public let category: SensorCategory
    public let source: SensorSource
    public let celsius: Double

    public init(
        id: String,
        name: String,
        category: SensorCategory,
        source: SensorSource,
        celsius: Double
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.source = source
        self.celsius = celsius
    }
}

/// Read-only snapshot of a single hardware fan.
public struct FanSnapshot: Sendable, Hashable {
    public let index: Int
    public let label: String
    public let actualRPM: Double
    public let minRPM: Double
    public let maxRPM: Double
    public let targetRPM: Double?
    public let mode: Int?
    public let modeKey: String?

    public init(
        index: Int,
        label: String,
        actualRPM: Double,
        minRPM: Double,
        maxRPM: Double,
        targetRPM: Double?,
        mode: Int?,
        modeKey: String?
    ) {
        self.index = index
        self.label = label
        self.actualRPM = actualRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
        self.targetRPM = targetRPM
        self.mode = mode
        self.modeKey = modeKey
    }
}

/// Read-only thermal & fan summary returned by `HardwareSensorReader`.
public struct FanSystemSnapshot: Sendable, Hashable {
    package internal(set) var reportedZeroFans = false
    public let fans: [FanSnapshot]
    public let hasFtst: Bool
    public let ftstValue: UInt64?

    public init(fans: [FanSnapshot], hasFtst: Bool, ftstValue: UInt64?) {
        self.fans = fans
        self.hasFtst = hasFtst
        self.ftstValue = ftstValue
    }
}
