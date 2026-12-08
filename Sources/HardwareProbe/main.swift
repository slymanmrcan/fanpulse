import Darwin
import Foundation
import HardwareSMC
import HardwareSensors
import LoadSampler

private let cliVersion = "0.1.0"

private struct ProbeOptions {
    var jsonOutput = false
    var summaryOnly = false
    var showHelp = false
    var showVersion = false
    var unknownFlag: String?

    static func parse(_ args: [String]) -> ProbeOptions {
        var opts = ProbeOptions()
        for arg in args.dropFirst() {
            switch arg {
            case "-h", "--help":
                opts.showHelp = true
            case "-v", "--version":
                opts.showVersion = true
            case "--json":
                opts.jsonOutput = true
            case "--summary":
                opts.summaryOnly = true
            default:
                opts.unknownFlag = arg
                return opts
            }
        }
        return opts
    }
}

private struct ProbeReport: Encodable {
    struct InventoryReport: Encodable {
        let totalReported: Int
        let discovered: Int
        let isComplete: Bool
        let temperatureCandidates: Int
        let iohidAvailable: Bool
    }

    struct FanReport: Encodable {
        let index: Int
        let label: String
        let actualRPM: Double
        let minRPM: Double
        let maxRPM: Double
        let targetRPM: Double?
        let modeKey: String?
        let mode: Int?
    }

    struct FanSystemReport: Encodable {
        let hasFtst: Bool
        let ftstValue: Int?
        let fans: [FanReport]
    }

    struct SensorReport: Encodable {
        let source: String
        let id: String
        let name: String
        let category: String
        let celsius: Double
    }

    struct LoadReport: Encodable {
        let cpuPercent: Double?
        let gpuPercent: Double?
    }

    let version: String
    let model: String
    let cpu: String
    let macOSVersion: String
    let readOnly: Bool
    let inventory: InventoryReport?
    let fanSystem: FanSystemReport?
    let categoryPeaksCelsius: [String: Double]
    let sensors: [SensorReport]?
    let load: LoadReport
}

private func printUsage() {
    print("""
    FanPulse Probe v\(cliVersion) — Read-only macOS hardware thermal & fan telemetry

    USAGE:
      fanpulse-probe [OPTIONS]

    OPTIONS:
      --json       Output machine-readable JSON (useful for scripts & bug reports)
      --summary    Omit the per-sensor detailed table
      -v, --version  Print version and exit
      -h, --help     Show this help message and exit
    """)
}

private func sysctlString(_ name: String) -> String {
    var size: Int = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
        return "unknown"
    }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else {
        return "unknown"
    }
    let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

private func runProbe(options: ProbeOptions) {
    let model = sysctlString("hw.model")
    let cpu = sysctlString("machdep.cpu.brand_string")
    let osVersion = ProcessInfo.processInfo.operatingSystemVersionString

    // 1. CPU & GPU Load Baseline
    let loadSampler = SystemLoadSampler()
    _ = loadSampler.sample()

    // 2. Open Read-Only SMC Connection
    let connection: SMCConnection
    do {
        connection = try SMCConnection(readOnly: true)
    } catch {
        fputs("ERROR: Could not open AppleSMC: \(error)\n", stderr)
        exit(1)
    }
    defer { connection.close() }

    let smcClient = SMCClient(transport: connection)
    let hidSource = LiveHIDTemperatureSource()
    let sensorReader = HardwareSensorReader(smc: smcClient, hid: hidSource)

    // 3. SMC Key Inventory (#KEY)
    let clock = ContinuousClock()
    let start = clock.now
    var tempKeyCount = 0
    var discoveryElapsed: Duration?
    var inventorySnapshot: SMCKeyInventory.Snapshot?
    do {
        let tempKeys = try sensorReader.discoverTemperatureKeys(budget: .milliseconds(100))
        discoveryElapsed = start.duration(to: clock.now)
        tempKeyCount = tempKeys.count
        inventorySnapshot = smcClient.inventory.snapshot()
    } catch {
        if !options.jsonOutput {
            fputs("WARNING: Key discovery failed: \(error)\n", stderr)
        }
    }

    // 4. Fan System Telemetry
    var fanSystem: FanSystemSnapshot?
    do {
        fanSystem = try sensorReader.readFanSystem()
    } catch {
        if !options.jsonOutput {
            fputs("WARNING: Fan telemetry failed: \(error)\n", stderr)
        }
    }

    // 5. Temperatures
    var readings: [TemperatureReading] = []
    var aggregates: [SensorCategory: Double] = [:]
    do {
        readings = try sensorReader.readTemperatures()
        aggregates = TemperatureSampleFilter.categoryMaxAggregates(from: readings)
    } catch {
        if !options.jsonOutput {
            fputs("WARNING: Temperature reading failed: \(error)\n", stderr)
        }
    }

    // 6. Live CPU & GPU Load (250 ms delta window)
    Thread.sleep(forTimeInterval: 0.25)
    let load = loadSampler.sample()

    if options.jsonOutput {
        var peaksMap: [String: Double] = [:]
        for (cat, val) in aggregates {
            peaksMap[cat.rawValue] = (val * 10).rounded() / 10
        }

        let invReport = inventorySnapshot.map {
            ProbeReport.InventoryReport(
                totalReported: $0.totalReported,
                discovered: $0.keys.count,
                isComplete: $0.isComplete,
                temperatureCandidates: tempKeyCount,
                iohidAvailable: hidSource.isAvailable
            )
        }

        let fanReport: ProbeReport.FanSystemReport? = fanSystem.map { sys in
            let fanItems: [ProbeReport.FanReport] = sys.fans.map { fan in
                ProbeReport.FanReport(
                    index: fan.index,
                    label: fan.label,
                    actualRPM: fan.actualRPM.rounded(),
                    minRPM: fan.minRPM.rounded(),
                    maxRPM: fan.maxRPM.rounded(),
                    targetRPM: fan.targetRPM?.rounded(),
                    modeKey: fan.modeKey,
                    mode: fan.mode
                )
            }
            return ProbeReport.FanSystemReport(
                hasFtst: sys.hasFtst,
                ftstValue: sys.ftstValue.map { Int($0) },
                fans: fanItems
            )
        }

        let sensorReports: [ProbeReport.SensorReport]? = options.summaryOnly
            ? nil
            : readings.map {
                ProbeReport.SensorReport(
                    source: $0.source.rawValue,
                    id: $0.id,
                    name: $0.name,
                    category: $0.category.rawValue,
                    celsius: ($0.celsius * 10).rounded() / 10
                )
            }

        let report = ProbeReport(
            version: cliVersion,
            model: model,
            cpu: cpu,
            macOSVersion: osVersion,
            readOnly: true,
            inventory: invReport,
            fanSystem: fanReport,
            categoryPeaksCelsius: peaksMap,
            sensors: sensorReports,
            load: ProbeReport.LoadReport(
                cpuPercent: load.cpuPercent.map { ($0 * 10).rounded() / 10 },
                gpuPercent: load.gpuPercent.map { ($0 * 10).rounded() / 10 }
            )
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report), let json = String(data: data, encoding: .utf8) {
            print(json)
        } else {
            fputs("ERROR: Failed to encode JSON report\n", stderr)
            exit(1)
        }
        return
    }

    // Human-readable output
    print("FanPulse Probe v\(cliVersion)")
    print("Model      : \(model)")
    print("CPU        : \(cpu)")
    print("macOS      : \(osVersion)")
    print("Write Mode : DISABLED (strictly read-only)\n")

    if let inv = inventorySnapshot {
        let elapsedStr = discoveryElapsed.map { "\($0)" } ?? "n/a"
        print("SMC #KEY Inventory:")
        print("  Total reported : \(inv.totalReported)")
        print("  Discovered     : \(inv.keys.count) (complete: \(inv.isComplete), elapsed: \(elapsedStr))")
        print("  T* candidates  : \(tempKeyCount)")
        print("  IOHID bridge   : \(hidSource.isAvailable ? "available" : "unavailable")\n")
    }

    if let fanSystem {
        print("Fan System (FNum = \(fanSystem.fans.count)):")
        print("  Ftst key       : \(fanSystem.hasFtst ? "present (value=\(fanSystem.ftstValue.map(String.init) ?? "unreadable"))" : "absent")")
        for fan in fanSystem.fans {
            let targetStr = fan.targetRPM.map { String(format: "%.0f", $0) } ?? "n/a"
            let modeStr = fan.mode.map(String.init) ?? "n/a"
            let modeKeyStr = fan.modeKey ?? "none"
            print(String(
                format: "  Fan %d [%-10s]: actual=%5.0f RPM | min=%4.0f | max=%4.0f | target=%s | %s=%s",
                fan.index,
                (fan.label as NSString).utf8String ?? "Fan",
                fan.actualRPM,
                fan.minRPM,
                fan.maxRPM,
                (targetStr as NSString).utf8String ?? "n/a",
                (modeKeyStr as NSString).utf8String ?? "none",
                (modeStr as NSString).utf8String ?? "n/a"
            ))
        }
        print("")
    }

    print("Category Peak Temperatures (\(readings.count) valid sensors):")
    for category in SensorCategory.allCases {
        if let peak = aggregates[category] {
            print(String(format: "  %-20s : %5.1f °C", (category.rawValue as NSString).utf8String ?? "", peak))
        }
    }

    if !options.summaryOnly {
        print("\nDetailed Sensors:")
        for r in readings {
            print(String(
                format: "  [%-5s] %-16s %-26s %5.1f °C  (%s)",
                (r.source.rawValue as NSString).utf8String ?? "",
                (r.id as NSString).utf8String ?? "",
                (r.name as NSString).utf8String ?? "",
                r.celsius,
                (r.category.rawValue as NSString).utf8String ?? ""
            ))
        }
    }
    print("")

    let cpuStr = load.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "n/a"
    let gpuStr = load.gpuPercent.map { String(format: "%.1f%%", $0) } ?? "n/a"
    print("System Load (250 ms window):")
    print("  CPU Usage : \(cpuStr)")
    print("  GPU Usage : \(gpuStr)")
}

private let options = ProbeOptions.parse(CommandLine.arguments)
if let bad = options.unknownFlag {
    fputs("ERROR: Unknown option '\(bad)'\n\n", stderr)
    printUsage()
    exit(2)
}
if options.showHelp {
    printUsage()
    exit(0)
}
if options.showVersion {
    print("fanpulse-probe \(cliVersion)")
    exit(0)
}
runProbe(options: options)
