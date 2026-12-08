import Foundation
import HardwareSMC
import Synchronization

/// Hybrid read-only sensor reader combining:
/// 1. Dynamic `#KEY` SMC temperature discovery + M1–M6/Intel catalog.
/// 2. IOHID battery-vs-GPU collision filtering (`TG0B`/`TG0H`/`TG0V`) and missing SSD/NAND supplementation.
/// 3. `TemperatureSampleFilter` (`< 10 °C` M4 die filter + 5-tick hold + fail-hot fallback).
/// 4. Read-only fan telemetry (`FNum`, `F*Ac`, `F*Mn`, `F*Mx`, `F*Tg`, `F*md`/`F*Md`, `Ftst`).
public final class HardwareSensorReader: Sendable {
    private let smc: SMCClient
    private let hid: any HIDTemperatureSource
    public let filter: TemperatureSampleFilter
    private let cachedTempKeys = Mutex<[SMCKey]?>(nil)

    public init(
        smc: SMCClient,
        hid: any HIDTemperatureSource = LiveHIDTemperatureSource(),
        filter: TemperatureSampleFilter = TemperatureSampleFilter()
    ) {
        self.smc = smc
        self.hid = hid
        self.filter = filter
    }

    public func invalidateDiscovery() {
        cachedTempKeys.withLock { $0 = nil }
        smc.invalidateCaches()
        filter.reset()
    }

    /// Discovers all candidate temperature SMC keys (`T*`, excluding bogus/calibration keys)
    /// using `#KEY` enumeration within a 100 ms budget.
    @discardableResult
    public func discoverTemperatureKeys(budget: Duration = .milliseconds(100)) throws(SMCError) -> [SMCKey] {
        if let cached = cachedTempKeys.withLock({ $0 }) {
            return cached
        }

        let allKeys = try smc.enumerateKeys(budget: budget)
        let tempKeys = allKeys.filter { key in
            let name = key.stringValue
            guard name.hasPrefix("T") else { return false }
            return !SensorCatalog.isExcluded(key: name)
        }.sorted()

        cachedTempKeys.withLock { $0 = tempKeys }
        return tempKeys
    }

    /// Reads valid temperature sensors from SMC + IOHID (read-only).
    /// When `lightweight == true` (popover closed), reads only die sensors (`CPU`/`GPU`)
    /// and skips IOHID enumeration to stay well under the `< 0.3%` idle CPU budget.
    public func readTemperatures(lightweight: Bool = false) throws(SMCError) -> [TemperatureReading] {
        let keys = try discoverTemperatureKeys()
        let hidEntries = (!lightweight && hid.isAvailable) ? hid.readEntries() : []
        let hasBatteryHID = !lightweight && HIDTemperatureAnalyzer.hasBatteryGasGauge(in: hidEntries)

        var readings: [TemperatureReading] = []
        readings.reserveCapacity(lightweight ? 32 : keys.count)

        for key in keys {
            let keyName = key.stringValue

            if lightweight {
                let quickDesc = SensorCatalog.descriptor(
                    for: keyName,
                    treatBatteryCollisionKeysAsBattery: SensorCatalog.batteryCollisionCandidates.contains(keyName)
                )
                guard quickDesc.category.isDieSensor else { continue }
            }

            guard let (info, bytes) = try? smc.readRaw(key: key) else {
                continue
            }

            // On laptops where IOHID reports a battery gas gauge, or if a TG*B/H/V key is `ioft`
            // on a system with battery sensors, reclassify it as battery rather than GPU.
            let isBatteryCollision = SensorCatalog.batteryCollisionCandidates.contains(keyName)
                && (hasBatteryHID || info.dataType == .ioft)

            let descriptor = SensorCatalog.descriptor(
                for: keyName,
                treatBatteryCollisionKeysAsBattery: isBatteryCollision
            )

            let rawTemp = try? SMCCodec.decodeDouble(type: info.dataType, bytes: bytes)
            guard let filtered = filter.filter(id: keyName, category: descriptor.category, rawCelsius: rawTemp) else {
                continue
            }

            readings.append(
                TemperatureReading(
                    id: keyName,
                    name: descriptor.name,
                    category: descriptor.category,
                    source: .smc,
                    celsius: filtered
                )
            )
        }

        // Supplement missing SSD/NAND sensors via IOHID if SMC did not provide any storage sensors.
        let hasSMCStorage = readings.contains { $0.category == .storage }
        if !lightweight && !hasSMCStorage && !hidEntries.isEmpty {
            let hidStorage = HIDTemperatureAnalyzer.extractStorageReadings(from: hidEntries)
            for item in hidStorage {
                if let filtered = filter.filter(id: item.id, category: .storage, rawCelsius: item.celsius) {
                    readings.append(
                        TemperatureReading(
                            id: item.id,
                            name: item.name,
                            category: .storage,
                            source: .iohid,
                            celsius: filtered
                        )
                    )
                }
            }
        }

        return readings.sorted { lhs, rhs in
            if lhs.category != rhs.category {
                return lhs.category < rhs.category
            }
            return lhs.id < rhs.id
        }
    }

    /// Reads read-only fan telemetry (`FNum`, `F*Ac/Mn/Mx/Tg/md/Md`, `Ftst`).
    public func readFanSystem() throws(SMCError) -> FanSystemSnapshot {
        let fanCount = Int((try? smc.readUInt(key: "FNum")) ?? 0)
        var fans: [FanSnapshot] = []
        fans.reserveCapacity(fanCount)

        for i in 0..<fanCount {
            let actual = (try? smc.readDouble(key: "F\(i)Ac")) ?? 0.0
            let minRPM = (try? smc.readDouble(key: "F\(i)Mn")) ?? 0.0
            let maxRPM = (try? smc.readDouble(key: "F\(i)Mx")) ?? 0.0
            let target = try? smc.readDouble(key: "F\(i)Tg")

            var label = "Fan \(i)"
            if let idKey = SMCKey("F\(i)ID"),
               let fds = try? smc.readFanDescription(key: idKey),
               !fds.id.isEmpty {
                label = fds.id
            }

            // Probe M5+ lowercase `F%dmd` first, then M1-M4 `F%dMd`.
            var mode: Int? = nil
            var modeKey: String? = nil
            if let lowerVal = try? smc.readUInt(key: "F\(i)md") {
                mode = Int(lowerVal)
                modeKey = "F\(i)md"
            } else if let upperVal = try? smc.readUInt(key: "F\(i)Md") {
                mode = Int(upperVal)
                modeKey = "F\(i)Md"
            }

            fans.append(
                FanSnapshot(
                    index: i,
                    label: label,
                    actualRPM: actual,
                    minRPM: minRPM,
                    maxRPM: maxRPM,
                    targetRPM: target,
                    mode: mode,
                    modeKey: modeKey
                )
            )
        }

        var hasFtst = false
        var ftstValue: UInt64? = nil
        if let ftstKey = SMCKey("Ftst"),
           let info = try? smc.keyInfo(for: ftstKey, bypassInventory: true),
           info.dataSize > 0 {
            hasFtst = true
            ftstValue = try? smc.readUInt(key: ftstKey)
        }

        return FanSystemSnapshot(fans: fans, hasFtst: hasFtst, ftstValue: ftstValue)
    }
}
