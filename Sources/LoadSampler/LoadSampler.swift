import Darwin
import Foundation
import IOKit
import Synchronization

/// Raw host CPU tick counters returned by `host_statistics(HOST_CPU_LOAD_INFO)`.
public struct CPUTickSample: Sendable, Equatable {
    public let user: UInt64
    public let system: UInt64
    public let idle: UInt64
    public let nice: UInt64

    public init(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64) {
        self.user = user
        self.system = system
        self.idle = idle
        self.nice = nice
    }

    /// Computes CPU usage percentage (0...100) between `previous` and `self`.
    public func usagePercent(since previous: CPUTickSample) -> Double {
        let dUser = user >= previous.user ? (user - previous.user) : 0
        let dSystem = system >= previous.system ? (system - previous.system) : 0
        let dIdle = idle >= previous.idle ? (idle - previous.idle) : 0
        let dNice = nice >= previous.nice ? (nice - previous.nice) : 0

        let active = dUser + dSystem + dNice
        let total = active + dIdle
        guard total > 0 else { return 0.0 }
        return min(100.0, max(0.0, (Double(active) / Double(total)) * 100.0))
    }
}

/// Snapshot of system CPU and GPU utilization (0...100%).
public struct SystemLoadSnapshot: Sendable, Equatable {
    /// Total CPU utilization percentage (`nil` on the very first baseline sample before a delta exists).
    public let cpuPercent: Double?
    /// GPU device utilization percentage from `IOAccelerator` (`nil` if unavailable).
    public let gpuPercent: Double?

    public init(cpuPercent: Double?, gpuPercent: Double?) {
        self.cpuPercent = cpuPercent
        self.gpuPercent = gpuPercent
    }
}

public protocol CPUTickProvider: Sendable {
    func readCPUTicks() -> CPUTickSample?
}

public protocol GPUUtilizationProvider: Sendable {
    func readGPUUtilizationPercent() -> Double?
}

/// Live CPU tick provider using Mach `host_statistics(HOST_CPU_LOAD_INFO)` (microsecond-cost, no `KERN_PROC_ALL`).
public struct LiveCPUTickProvider: CPUTickProvider, Sendable {
    public init() {}

    public func readCPUTicks() -> CPUTickSample? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )

        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }

        guard kr == KERN_SUCCESS else { return nil }

        return CPUTickSample(
            user: UInt64(info.cpu_ticks.0),
            system: UInt64(info.cpu_ticks.1),
            idle: UInt64(info.cpu_ticks.2),
            nice: UInt64(info.cpu_ticks.3)
        )
    }
}

/// Live GPU utilization provider using IOKit `IOAccelerator` -> `PerformanceStatistics`.
public struct LiveGPUUtilizationProvider: GPUUtilizationProvider, Sendable {
    public init() {}

    public func readGPUUtilizationPercent() -> Double? {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        let kr = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &iterator
        )
        guard kr == kIOReturnSuccess, iterator != IO_OBJECT_NULL else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var maxUtilization: Double? = nil

        while case let service = IOIteratorNext(iterator), service != IO_OBJECT_NULL {
            defer { IOObjectRelease(service) }

            guard let prop = IORegistryEntryCreateCFProperty(
                service,
                "PerformanceStatistics" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? [String: Any] else {
                continue
            }

            if let value = Self.extractUtilization(from: prop) {
                let clamped = min(100.0, max(0.0, value))
                if let current = maxUtilization {
                    maxUtilization = max(current, clamped)
                } else {
                    maxUtilization = clamped
                }
            }
        }

        return maxUtilization
    }

    internal static func extractUtilization(from stats: [String: Any]) -> Double? {
        let candidateKeys = [
            "Device Utilization %",
            "GPU Activity(%)",
            "Renderer Utilization %",
        ]
        for key in candidateKeys {
            if let num = stats[key] as? NSNumber {
                return num.doubleValue
            }
        }
        return nil
    }
}

/// Thread-safe, microsecond-cost CPU + GPU load sampler.
public final class SystemLoadSampler: Sendable {
    private let cpuProvider: any CPUTickProvider
    private let gpuProvider: any GPUUtilizationProvider
    private let previousTicks = Mutex<CPUTickSample?>(nil)

    public init(
        cpuProvider: any CPUTickProvider = LiveCPUTickProvider(),
        gpuProvider: any GPUUtilizationProvider = LiveGPUUtilizationProvider()
    ) {
        self.cpuProvider = cpuProvider
        self.gpuProvider = gpuProvider
    }

    public func reset() {
        previousTicks.withLock { $0 = nil }
    }

    /// Takes a CPU delta + GPU utilization sample.
    /// The very first call establishes the CPU tick baseline (`cpuPercent == nil`);
    /// all subsequent calls return accurate CPU % over the interval since the previous sample.
    public func sample() -> SystemLoadSnapshot {
        let currentCPU = cpuProvider.readCPUTicks()
        let cpuPercent: Double? = previousTicks.withLock { prev in
            defer {
                if let currentCPU {
                    prev = currentCPU
                }
            }
            guard let prev, let currentCPU else {
                return nil
            }
            return currentCPU.usagePercent(since: prev)
        }

        let gpuPercent = gpuProvider.readGPUUtilizationPercent()
        return SystemLoadSnapshot(cpuPercent: cpuPercent, gpuPercent: gpuPercent)
    }
}
