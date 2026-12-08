import Foundation
import HardwareSensors

/// Fail-hot (maximum) temperature aggregates across logical thermal domains.
public struct ThermalAggregates: Sendable, Equatable {
    /// Fail-hot maximum across all CPU categories (`cpuP`, `cpuE`, `cpu`).
    public let cpu: Double?
    public let cpuP: Double?
    public let cpuE: Double?
    public let gpu: Double?
    public let memory: Double?
    public let storage: Double?
    public let battery: Double?
    public let ambient: Double?

    public init(
        cpu: Double? = nil,
        cpuP: Double? = nil,
        cpuE: Double? = nil,
        gpu: Double? = nil,
        memory: Double? = nil,
        storage: Double? = nil,
        battery: Double? = nil,
        ambient: Double? = nil
    ) {
        self.cpu = cpu
        self.cpuP = cpuP
        self.cpuE = cpuE
        self.gpu = gpu
        self.memory = memory
        self.storage = storage
        self.battery = battery
        self.ambient = ambient
    }

    /// Primary SoC die temperature: fail-hot max of `cpu` and `gpu`.
    public var primaryDie: Double? {
        switch (cpu, gpu) {
        case let (c?, g?): return max(c, g)
        case let (c?, nil): return c
        case let (nil, g?): return g
        case (nil, nil): return nil
        }
    }
}

/// Aggregates filtered `TemperatureReading` arrays into fail-hot domain aggregates (`agg:cpu`, `agg:cpu.p`, `agg:cpu.e`, `agg:gpu`, etc.).
public enum SensorAggregator: Sendable {
    public static func aggregate(_ readings: [TemperatureReading]) -> ThermalAggregates {
        let perCategory = TemperatureSampleFilter.categoryMaxAggregates(from: readings)

        let cpuP = perCategory[.cpuP]
        let cpuE = perCategory[.cpuE]
        let cpuGeneric = perCategory[.cpu]

        let cpuCandidates = [cpuP, cpuE, cpuGeneric].compactMap { $0 }
        let cpuMax = cpuCandidates.max()

        return ThermalAggregates(
            cpu: cpuMax,
            cpuP: cpuP,
            cpuE: cpuE,
            gpu: perCategory[.gpu],
            memory: perCategory[.memory],
            storage: perCategory[.storage],
            battery: perCategory[.battery],
            ambient: perCategory[.ambient]
        )
    }
}
