import Foundation
import HardwareSMC
import Testing
@testable import HardwareSensors

private struct MockHIDSource: HIDTemperatureSource, Sendable {
    let isAvailable: Bool
    let entries: [HIDTemperatureEntry]

    func readEntries() -> [HIDTemperatureEntry] { entries }
}

@Suite("HardwareSensors Tests")
struct HardwareSensorsTests {

    @Test("TemperatureSampleFilter rejects M4 <10°C die placeholders and holds last valid for 5 ticks")
    func dieFilterHoldAndDrop() {
        let filter = TemperatureSampleFilter(maxStaleTicks: 5)

        // Initial bogus M4 power-gated reading (3.2 °C) with no prior history -> nil
        #expect(filter.filter(id: "Tp09", category: .cpuP, rawCelsius: 3.2) == nil)

        // Valid reading -> accepted
        #expect(filter.filter(id: "Tp09", category: .cpuP, rawCelsius: 58.0) == 58.0)

        // 5 consecutive invalid readings -> holds 58.0
        for _ in 0..<5 {
            #expect(filter.filter(id: "Tp09", category: .cpuP, rawCelsius: 2.1) == 58.0)
        }

        // 6th consecutive invalid reading -> dropped (fail-hot fallback to other sensors in group)
        #expect(filter.filter(id: "Tp09", category: .cpuP, rawCelsius: 2.1) == nil)
    }

    @Test("IOHID battery gas-gauge collision reclassifies TG0B/TG0H/TG0V out of GPU")
    func batteryCollisionFilter() throws {
        let mockSMC = InMemorySMCTransport()
        mockSMC.setDouble(key: "Tg0f", type: .flt, value: 64.0)
        mockSMC.setDouble(key: "TG0B", type: .ioft, value: 32.5)
        mockSMC.setDouble(key: "Tp09", type: .flt, value: 55.0)
        mockSMC.setDouble(key: "Tp01", type: .flt, value: 4.1) // M4 power-gated -> filtered out

        let mockHID = MockHIDSource(isAvailable: true, entries: [
            HIDTemperatureEntry(product: "gas gauge battery", celsius: 32.5),
            HIDTemperatureEntry(product: "NAND CH0 temp", celsius: 38.0),
            HIDTemperatureEntry(product: "tcal", celsius: 25.0), // excluded calibration constant
        ])

        let client = SMCClient(transport: mockSMC)
        let reader = HardwareSensorReader(smc: client, hid: mockHID)

        let readings = try reader.readTemperatures()

        // Tp01 (4.1 °C) must be filtered out
        #expect(readings.contains(where: { $0.id == "Tp01" }) == false)
        // Tp09 must be CPU P-Core
        #expect(readings.first(where: { $0.id == "Tp09" })?.category == .cpuP)
        // Tg0f must be GPU
        #expect(readings.first(where: { $0.id == "Tg0f" })?.category == .gpu)
        // TG0B must be Battery, NOT GPU
        #expect(readings.first(where: { $0.id == "TG0B" })?.category == .battery)
        // Missing SMC storage must be supplemented by IOHID NAND, excluding tcal
        let storage = readings.filter { $0.category == .storage }
        #expect(storage.count == 1)
        #expect(storage.first?.source == .iohid)
        #expect(storage.first?.celsius == 38.0)

        // Category max aggregates should report GPU = 64.0 (unpolluted by 32.5 battery)
        let agg = TemperatureSampleFilter.categoryMaxAggregates(from: readings)
        #expect(agg[.gpu] == 64.0)
        #expect(agg[.battery] == 32.5)
    }

    @Test("FanSystemSnapshot reads M4 fan telemetry and Ftst state")
    func fanSystemSnapshotM4() throws {
        let mockSMC = InMemorySMCTransport()
        mockSMC.setDouble(key: "FNum", type: .ui8, value: 1)
        mockSMC.setDouble(key: "F0Ac", type: .flt, value: 1000.0)
        mockSMC.setDouble(key: "F0Mn", type: .flt, value: 1000.0)
        mockSMC.setDouble(key: "F0Mx", type: .flt, value: 4900.0)
        mockSMC.setDouble(key: "F0Tg", type: .flt, value: 1000.0)
        mockSMC.setDouble(key: "F0Md", type: .ui8, value: 0)
        mockSMC.setDouble(key: "Ftst", type: .ui8, value: 0)

        let reader = HardwareSensorReader(smc: SMCClient(transport: mockSMC), hid: MockHIDSource(isAvailable: false, entries: []))
        let fanSystem = try reader.readFanSystem()

        #expect(fanSystem.fans.count == 1)
        #expect(fanSystem.fans[0].actualRPM == 1000.0)
        #expect(fanSystem.fans[0].minRPM == 1000.0)
        #expect(fanSystem.fans[0].maxRPM == 4900.0)
        #expect(fanSystem.fans[0].mode == 0)
        #expect(fanSystem.fans[0].modeKey == "F0Md")
        #expect(fanSystem.hasFtst == true)
        #expect(fanSystem.ftstValue == 0)
    }

    @Test("Fan mode readback uses the per-fan Intel bit when mode keys are absent")
    func intelModeReadback() throws {
        let smc = InMemorySMCTransport()
        smc.set(key: "FNum", type: .ui8, bytes: [2])
        smc.set(key: "FS! ", type: .ui16, bytes: [0, 2])
        let reader = HardwareSensorReader(smc: SMCClient(transport: smc))
        let fans = try reader.readFanSystem().fans
        #expect(fans.map(\.mode) == [0, 1])
        #expect(fans.map(\.modeKey) == ["FS! ", "FS! "])
        #expect(smc.writeLog.isEmpty)
    }

    @Test("Budget-truncated #KEY scan is not cached: temperature keys are found on the next read")
    func partialDiscoveryIsRetried() throws {
        let mockSMC = InMemorySMCTransport()
        // 64 non-temperature keys precede the T* keys in #KEY index order, as on real hardware.
        for i in 0..<64 {
            mockSMC.set(key: String(format: "A%03d", i), type: .ui8, bytes: [0])
        }
        mockSMC.setDouble(key: "Tp09", type: .flt, value: 55.0)

        let reader = HardwareSensorReader(smc: SMCClient(transport: mockSMC), hid: MockHIDSource(isAvailable: false, entries: []))

        // A zero budget stops the scan at index 32, before any T* key (slow-boot simulation).
        let partial = try reader.discoverTemperatureKeys(budget: .zero)
        #expect(partial.isEmpty)
        #expect(reader.hasCompleteDiscovery == false)

        // The truncated result must not stick: the next read rescans and finds the sensor.
        let readings = try reader.readTemperatures(lightweight: true)
        #expect(readings.map(\.id) == ["Tp09"])
        #expect(reader.hasCompleteDiscovery == true)
    }
}
