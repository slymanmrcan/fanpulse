import Foundation
import Synchronization
import Testing
@testable import LoadSampler

private final class MockCPUProvider: CPUTickProvider, Sendable {
    private let samples: Mutex<[CPUTickSample]>

    init(_ samples: [CPUTickSample]) {
        self.samples = Mutex(samples)
    }

    func readCPUTicks() -> CPUTickSample? {
        samples.withLock { list in
            guard !list.isEmpty else { return nil }
            return list.removeFirst()
        }
    }
}

private struct MockGPUProvider: GPUUtilizationProvider, Sendable {
    let value: Double?
    func readGPUUtilizationPercent() -> Double? { value }
}

@Suite("LoadSampler Tests")
struct LoadSamplerTests {

    @Test("CPU tick delta calculation computes exact utilization percentage")
    func cpuDeltaCalculation() {
        let t0 = CPUTickSample(user: 100, system: 50, idle: 850, nice: 0)
        // +60 user, +15 system, +25 idle -> 75 / 100 = 75%
        let t1 = CPUTickSample(user: 160, system: 65, idle: 875, nice: 0)
        #expect(abs(t1.usagePercent(since: t0) - 75.0) < 0.001)

        // Zero delta -> 0%
        #expect(t1.usagePercent(since: t1) == 0.0)
    }

    @Test("SystemLoadSampler establishes baseline on first call and reports delta on second")
    func samplerBaselineAndDelta() {
        let cpu = MockCPUProvider([
            CPUTickSample(user: 1000, system: 500, idle: 8500, nice: 0),
            CPUTickSample(user: 1040, system: 520, idle: 8540, nice: 0), // 60 active / 100 total = 60%
        ])
        let gpu = MockGPUProvider(value: 42.0)
        let sampler = SystemLoadSampler(cpuProvider: cpu, gpuProvider: gpu)

        let first = sampler.sample()
        #expect(first.cpuPercent == nil)
        #expect(first.gpuPercent == 42.0)

        let second = sampler.sample()
        #expect(second.cpuPercent != nil)
        #expect(abs((second.cpuPercent ?? 0) - 60.0) < 0.001)
        #expect(second.gpuPercent == 42.0)
    }

    @Test("GPU PerformanceStatistics parser prefers Device Utilization %")
    func gpuStatsParser() {
        let stats: [String: Any] = [
            "Device Utilization %": NSNumber(value: 37),
            "Renderer Utilization %": NSNumber(value: 12),
        ]
        #expect(LiveGPUUtilizationProvider.extractUtilization(from: stats) == 37.0)

        let fallbackStats: [String: Any] = [
            "GPU Activity(%)": NSNumber(value: 64),
        ]
        #expect(LiveGPUUtilizationProvider.extractUtilization(from: fallbackStats) == 64.0)
    }
}
