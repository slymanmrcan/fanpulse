import FanControlHelperCore
import Foundation
import HardwareSMC
import HardwareSensors
import HelperXPC
import LoadSampler
import MonitorAppCore
import Synchronization
import Testing
import ThermalControlCore

private struct FixedPowerSourceProvider: PowerSourceProvider {
    let source: PowerSource
    func currentPowerSource() -> PowerSource { source }
}

private final class FixedCPUTickProvider: CPUTickProvider, Sendable {
    private let ticks = Mutex<[CPUTickSample]>([])

    init(samples: [CPUTickSample]) {
        self.ticks.withLock { $0 = samples }
    }

    func readCPUTicks() -> CPUTickSample? {
        ticks.withLock { list in
            guard !list.isEmpty else { return nil }
            if list.count == 1 { return list[0] }
            return list.removeFirst()
        }
    }
}

private struct FixedGPUProvider: GPUUtilizationProvider {
    let percent: Double?
    func readGPUUtilizationPercent() -> Double? { percent }
}

private struct EmptyHIDSource: HIDTemperatureSource {
    var isAvailable: Bool { false }
    func readEntries() -> [HIDTemperatureEntry] { [] }
}

private final class SpyFanCommandClient: FanCommandClient, Sendable {
    struct Log: Sendable {
        var setTargetsCalls: [[Int: Double]] = []
        var heartbeatCount: Int = 0
        var restoreCount: Int = 0
        var invalidated: Bool = false
        var activeHold: Bool = false
        var lastTargets: [Int: Double] = [:]
    }

    private let log = Mutex(Log())

    var snapshot: Log {
        log.withLock { $0 }
    }

    private func makeState(hold: Bool, targets: [Int: Double]) -> HelperStateSnapshot {
        HelperStateSnapshot(
            hasActiveHold: hold,
            ownerPID: hold ? 1234 : 0,
            appliedTargets: targets,
            thermalFloorActive: false,
            thermalFloorMaxCelsius: nil,
            isSleeping: false,
            releasePending: false,
            lastError: nil,
            helperPID: 9999
        )
    }

    func setFanTargets(_ targets: [Int: Double]) async throws(HelperXPCError) -> HelperCommandResponse {
        let state = log.withLock { l -> HelperStateSnapshot in
            l.setTargetsCalls.append(targets)
            l.activeHold = true
            l.lastTargets = targets
            return makeState(hold: true, targets: targets)
        }
        return HelperCommandResponse(ok: true, appliedTargets: targets, state: state)
    }

    func heartbeat() async throws(HelperXPCError) -> HelperCommandResponse {
        let state = log.withLock { l -> HelperStateSnapshot in
            l.heartbeatCount += 1
            return makeState(hold: l.activeHold, targets: l.lastTargets)
        }
        return HelperCommandResponse(ok: true, appliedTargets: state.appliedTargets, state: state)
    }

    func restoreAutomatic() async throws(HelperXPCError) -> HelperCommandResponse {
        let state = log.withLock { l -> HelperStateSnapshot in
            l.restoreCount += 1
            l.activeHold = false
            l.lastTargets = [:]
            return makeState(hold: false, targets: [:])
        }
        return HelperCommandResponse(ok: true, appliedTargets: [:], state: state)
    }

    func getHelperState() async throws(HelperXPCError) -> HelperStateSnapshot {
        log.withLock { makeState(hold: $0.activeHold, targets: $0.lastTargets) }
    }

    func invalidate() {
        log.withLock { $0.invalidated = true }
    }
}

private func makeMockM4Transport(cpuTemp: Double = 60.0, actualRPM: Double = 1000.0) -> InMemorySMCTransport {
    let transport = InMemorySMCTransport()
    transport.set(key: "FNum", type: .ui8, bytes: [1])
    transport.setDouble(key: "F0Ac", type: .flt, value: actualRPM)
    transport.setDouble(key: "F0Mn", type: .flt, value: 1000.0)
    transport.setDouble(key: "F0Mx", type: .flt, value: 4900.0)
    transport.setDouble(key: "F0Tg", type: .flt, value: 1000.0)
    transport.set(key: "F0Md", type: .ui8, bytes: [0])
    transport.setDouble(key: "Tp01", type: .flt, value: cpuTemp)
    transport.setDouble(key: "Tg05", type: .flt, value: cpuTemp - 4.0)
    return transport
}

@Suite("MonitorAppCore Tests")
struct MonitorAppCoreTests {

    @Test("RingBuffer wraps around chronologically and ThermalHistoryStore stays strictly under 0.5 MB")
    func testRingBufferAndMemoryCeiling() {
        var ring = RingBuffer<Int>(capacity: 4)
        for i in 1...6 {
            ring.append(i)
        }
        #expect(ring.count == 4)
        #expect(ring.isFull)
        #expect(ring.latest == 6)
        #expect(ring.orderedElements() == [3, 4, 5, 6])

        var store = ThermalHistoryStore(maxSeries: 32, capacityPerSeries: 512)
        // Attempt to insert 50 distinct series with 600 samples each
        for s in 0..<50 {
            let key = "sensor:\(s)"
            for i in 0..<600 {
                store.record(seriesID: key, value: Double(i), timestamp: Double(i))
            }
        }

        #expect(store.seriesCount == 32)
        #expect(store.points(for: "sensor:49").count == 512)
        #expect(store.points(for: "sensor:49").first?.value == 88.0)
        #expect(store.points(for: "sensor:49").last?.value == 599.0)
        #expect(store.estimatedMemoryBytes < 512 * 1024)
        #expect(store.maxPossibleMemoryBytes < 512 * 1024)
    }

    @Test("PollingIntervalPolicy switches between 2s AC, 10s Battery, and nil pause when Silent + hidden + no menu bar metrics")
    func testPollingIntervalPolicy() {
        var policy = PollingIntervalPolicy(acIntervalSeconds: 2.0, batteryIntervalSeconds: 10.0)
        let noMetrics = MenuBarDisplayOptions(showTemperature: false, showCPULoad: false, showGPULoad: false, showFanRPM: false)
        let tempOnly = MenuBarDisplayOptions(showTemperature: true, showCPULoad: false, showGPULoad: false, showFanRPM: false)

        // Silent + popover closed + no metrics -> paused (nil)
        #expect(policy.effectiveInterval(powerSource: .ac, isAutomaticOnly: true, isPopoverVisible: false, menuBarOptions: noMetrics) == nil)
        #expect(policy.effectiveInterval(powerSource: .battery, isAutomaticOnly: true, isPopoverVisible: false, menuBarOptions: noMetrics) == nil)

        // Silent + popover open -> active
        #expect(policy.effectiveInterval(powerSource: .ac, isAutomaticOnly: true, isPopoverVisible: true, menuBarOptions: noMetrics) == 2.0)
        #expect(policy.effectiveInterval(powerSource: .battery, isAutomaticOnly: true, isPopoverVisible: true, menuBarOptions: noMetrics) == 10.0)

        // Silent + popover closed + menu bar temp -> active
        #expect(policy.effectiveInterval(powerSource: .ac, isAutomaticOnly: true, isPopoverVisible: false, menuBarOptions: tempOnly) == 2.0)
        #expect(policy.effectiveInterval(powerSource: .battery, isAutomaticOnly: true, isPopoverVisible: false, menuBarOptions: tempOnly) == 10.0)

        // Active control profile (not automatic-only) + popover closed + no metrics -> still polls
        #expect(policy.effectiveInterval(powerSource: .ac, isAutomaticOnly: false, isPopoverVisible: false, menuBarOptions: noMetrics) == 2.0)

        // Clamping AC interval to [1.0, 10.0]
        policy.acIntervalSeconds = 0.2
        #expect(policy.acIntervalSeconds == 1.0)
        policy.acIntervalSeconds = 45.0
        #expect(policy.acIntervalSeconds == 10.0)
    }

    @Test("VisibilityGate (WhileVisibleModifier) gates UI updates strictly on non-occluded open window")
    func testVisibilityGate() {
        var gate = VisibilityGate()
        #expect(!gate.isEffectivelyVisible)

        // Window visible, not occluded, but container closed -> still false
        _ = gate.updateWindowState(attached: true, visible: true, occluded: false)
        #expect(!gate.isEffectivelyVisible)

        // Open container -> transitions to true
        let becameVisible = gate.setContainerOpen(true)
        #expect(becameVisible)
        #expect(gate.isEffectivelyVisible)

        // Window becomes occluded -> transitions to false
        let becameOccluded = gate.updateWindowState(attached: true, visible: true, occluded: true)
        #expect(becameOccluded)
        #expect(!gate.isEffectivelyVisible)

        // Window un-occluded -> transitions back to true
        let unoccluded = gate.updateWindowState(attached: true, visible: true, occluded: false)
        #expect(unoccluded)
        #expect(gate.isEffectivelyVisible)

        // Container closes -> transitions to false
        let closed = gate.setContainerOpen(false)
        #expect(closed)
        #expect(!gate.isEffectivelyVisible)
    }

    @Test("MenuBarFormatter formats compactly and emits updates only when text changes")
    func testMenuBarFormatter() {
        var formatter = MenuBarFormatter()
        let optsTwo = MenuBarDisplayOptions(showTemperature: true, showCPULoad: false, showGPULoad: false, showFanRPM: true)

        let firstTwo = formatter.nextTitleIfChanged(
            primaryCelsius: 62.4,
            cpuLoadPercent: 48.6,
            gpuLoadPercent: 12.0,
            primaryFanRPM: 2144.0,
            options: optsTwo
        )
        #expect(firstTwo == "62° · 2.1k")

        // Identical rounded values -> suppressed (nil)
        let secondTwo = formatter.nextTitleIfChanged(
            primaryCelsius: 62.1,
            cpuLoadPercent: 49.2,
            gpuLoadPercent: 80.0,
            primaryFanRPM: 2142.0,
            options: optsTwo
        )
        #expect(secondTwo == nil)

        // 3–4 metrics -> compact 2-row stacked layout
        let optsThree = MenuBarDisplayOptions(showTemperature: true, showCPULoad: true, showGPULoad: false, showFanRPM: true)
        let third = formatter.nextTitleIfChanged(
            primaryCelsius: 63.0,
            cpuLoadPercent: 49.2,
            gpuLoadPercent: 80.0,
            primaryFanRPM: 2142.0,
            options: optsThree
        )
        #expect(third == "63° 2.1k\nC49%")

        let optsFour = MenuBarDisplayOptions(showTemperature: true, showCPULoad: true, showGPULoad: true, showFanRPM: true)
        let fourth = formatter.nextTitleIfChanged(
            primaryCelsius: 61.4,
            cpuLoadPercent: 18.0,
            gpuLoadPercent: 6.0,
            primaryFanRPM: 1000.0,
            options: optsFour
        )
        #expect(fourth == "61° 1.0k\nC18% G6%")
    }

    @Test("HardwarePoller sends setFanTargets on change, heartbeats every 5s, restores automatic on Silent and gracefulShutdown")
    func testHardwarePollerControlAndXPCFlow() async {
        let transport = makeMockM4Transport(cpuTemp: 75.0, actualRPM: 1500.0)
        let smc = SMCClient(transport: transport)
        let reader = HardwareSensorReader(smc: smc, hid: EmptyHIDSource())
        let loadSampler = SystemLoadSampler(
            cpuProvider: FixedCPUTickProvider(samples: [
                CPUTickSample(user: 100, system: 50, idle: 850, nice: 0),
                CPUTickSample(user: 200, system: 100, idle: 900, nice: 0),
            ]),
            gpuProvider: FixedGPUProvider(percent: 15.0)
        )
        let spy = SpyFanCommandClient()
        let prefs = MonitorPreferences(profileMode: .aggressiveBuild)

        let poller = HardwarePoller(
            sensorReader: reader,
            loadSampler: loadSampler,
            powerSourceProvider: FixedPowerSourceProvider(source: .ac),
            commandClient: spy,
            preferences: prefs,
            heartbeatIntervalSeconds: 5.0
        )

        // Tick 1 at t=100s: initial Aggressive/Build target applied via XPC
        let snap1 = await poller.pollOnce(now: 100.0)
        #expect(snap1.primaryDieCelsius == 75.0)
        #expect(spy.snapshot.setTargetsCalls.count == 1)
        #expect(spy.snapshot.activeHold == true)

        // Tick 2 at t=102s: steady temp, within deadband & < 5s heartbeat -> no new write or heartbeat
        _ = await poller.pollOnce(now: 102.0)
        #expect(spy.snapshot.heartbeatCount == 0)

        // Tick 3 at t=106s (>= 5s since last target/heartbeat): heartbeat sent
        _ = await poller.pollOnce(now: 106.0)
        #expect(spy.snapshot.heartbeatCount >= 1 || spy.snapshot.setTargetsCalls.count >= 2)

        // History recorded into bounded RingBuffer
        let history = await poller.chartHistorySnapshot()
        #expect(history.primaryTemp.count == 3)
        #expect(history.fanActualRPM.count == 3)
        #expect(history.estimatedMemoryBytes < 512 * 1024)

        // Switch to Silent -> immediately restores automatic
        var silentPrefs = prefs
        silentPrefs.profileMode = .silent
        await poller.updatePreferences(silentPrefs)
        #expect(spy.snapshot.restoreCount == 1)
        #expect(spy.snapshot.activeHold == false)

        // Graceful shutdown -> restores automatic + invalidates XPC
        await poller.gracefulShutdown()
        #expect(spy.snapshot.invalidated == true)
    }

    @Test("HardwarePoller Manual mode clamps RPM to hardware bounds and still enforces 95°C emergency Max override")
    func testManualModeClampAndEmergencyOverride() async {
        let transport = makeMockM4Transport(cpuTemp: 55.0, actualRPM: 1200.0)
        let smc = SMCClient(transport: transport)
        let reader = HardwareSensorReader(smc: smc, hid: EmptyHIDSource())
        let spy = SpyFanCommandClient()

        var prefs = MonitorPreferences(profileMode: .manual)
        prefs.manualTargetsRPM = [0: 9999.0] // above maxRPM (4900)

        let poller = HardwarePoller(
            sensorReader: reader,
            loadSampler: SystemLoadSampler(
                cpuProvider: FixedCPUTickProvider(samples: [CPUTickSample(user: 10, system: 5, idle: 85, nice: 0)]),
                gpuProvider: FixedGPUProvider(percent: 0.0)
            ),
            powerSourceProvider: FixedPowerSourceProvider(source: .ac),
            commandClient: spy,
            preferences: prefs
        )

        // Clamped to hardware maxRPM = 4900
        let snap1 = await poller.pollOnce(now: 10.0)
        #expect(snap1.appliedTargetsRPM[0] == 4900.0)

        // Lower manual target to 1500 RPM
        prefs.manualTargetsRPM = [0: 1500.0]
        await poller.updatePreferences(prefs)
        let snap2 = await poller.pollOnce(now: 12.0)
        #expect(snap2.appliedTargetsRPM[0] == 1500.0)

        // Spike die temperature to 96°C -> SafetyPolicy forces 4900 RPM emergency override even in Manual mode
        transport.setDouble(key: "Tp01", type: .flt, value: 96.0)
        let snap3 = await poller.pollOnce(now: 14.0)
        #expect(snap3.appliedTargetsRPM[0] == 4900.0)
        if case .emergencyMax = snap3.evaluation?.safetyDecision {
            // expected
        } else {
            Issue.record("Expected emergencyMax safety decision at 96°C in manual mode")
        }
    }

    @Test("HardwarePoller integrates end-to-end with live anonymous XPC FanControlHelperServer")
    func testEndToEndAnonymousXPCWithPoller() async throws {
        struct StaticThermalSource: ThermalFloorTemperatureSource {
            let maxDie: Double?
            func readCriticalMaxCelsius() -> Double? { maxDie }
        }

        let transport = makeMockM4Transport(cpuTemp: 82.0, actualRPM: 1000.0)
        let helperSMC = SMCClient(transport: transport)
        let handoff = FanHandoff(client: helperSMC)
        let controller = HelperController(
            smcClient: helperSMC,
            handoff: handoff,
            thermalSource: StaticThermalSource(maxDie: 82.0)
        )
        let server = try HelperXPCServer(
            anonymousWithSigningMode: .insecureAnonymousTestingOnly,
            controller: controller
        )
        server.resume()
        defer { server.invalidate() }

        let xpcClient = try HelperXPCClient(endpoint: server.endpoint, signingMode: .insecureAnonymousTestingOnly)
        let liveClient = LiveFanCommandClient(client: xpcClient)

        let poller = HardwarePoller(
            sensorReader: HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource()),
            loadSampler: SystemLoadSampler(
                cpuProvider: FixedCPUTickProvider(samples: [
                    CPUTickSample(user: 0, system: 0, idle: 100, nice: 0),
                    CPUTickSample(user: 80, system: 10, idle: 110, nice: 0),
                ]),
                gpuProvider: FixedGPUProvider(percent: 10.0)
            ),
            powerSourceProvider: FixedPowerSourceProvider(source: .ac),
            commandClient: liveClient,
            preferences: MonitorPreferences(profileMode: .aggressiveBuild)
        )

        let snap = await poller.pollOnce(now: 1.0)
        #expect(snap.helperError == nil)
        #expect(snap.helperState?.hasActiveHold == true)
        #expect((snap.appliedTargetsRPM[0] ?? 0) > 2000.0)

        // Verify helper wrote F0Md=1 to SMC
        #expect((try? helperSMC.readUInt(key: "F0Md")) == 1)

        // Graceful shutdown restores F0Md=0 automatically
        await poller.gracefulShutdown()
        #expect((try? helperSMC.readUInt(key: "F0Md")) == 0)
    }

    @Test("HardwarePoller caps active-control poll interval to heartbeatIntervalSeconds on battery to prevent watchdog expiry")
    func testActiveControlHeartbeatMarginOnBattery() async {
        let transport = makeMockM4Transport(cpuTemp: 60.0, actualRPM: 1200.0)
        let reader = HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource())

        // Battery power (10s default) + Aggressive profile -> must clamp to 5.0s heartbeat interval
        let activePoller = HardwarePoller(
            sensorReader: reader,
            powerSourceProvider: FixedPowerSourceProvider(source: .battery),
            preferences: MonitorPreferences(
                profileMode: .aggressiveBuild,
                pollingPolicy: PollingIntervalPolicy(acIntervalSeconds: 10.0, batteryIntervalSeconds: 10.0)
            )
        )
        #expect(await activePoller.currentEffectivePollInterval() == HelperXPCConstants.defaultHeartbeatIntervalSeconds)

        // Silent profile on battery with menu bar temp -> still uses full 10.0s battery interval
        let silentPoller = HardwarePoller(
            sensorReader: reader,
            powerSourceProvider: FixedPowerSourceProvider(source: .battery),
            preferences: MonitorPreferences(
                profileMode: .silent,
                menuBarDisplay: MenuBarDisplayOptions(showTemperature: true, showFanRPM: false),
                pollingPolicy: PollingIntervalPolicy(acIntervalSeconds: 2.0, batteryIntervalSeconds: 10.0)
            )
        )
        #expect(await silentPoller.currentEffectivePollInterval() == 10.0)
    }

    @Test("TelemetryLogger appends valid JSONL lines and rotates cleanly at maxFileBytes")
    func testTelemetryLoggerWritesAndRotates() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fanpulse-telemetry-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logFile = dir.appendingPathComponent("metrics.jsonl")
        let logger = TelemetryLogger(fileURL: logFile, maxFileBytes: 4096)

        for i in 0..<30 {
            logger.record(entry: TelemetryLogEntry(
                ts: "2026-12-08T05:00:\(String(format: "%02d", i))Z",
                profile: "aggressiveBuild",
                primaryC: 50.0 + Double(i) * 0.2,
                smoothedC: 50.0,
                rateCps: 0.1,
                cpuPct: 18.5,
                gpuPct: 6.0,
                curveFrac: 0.1,
                loadFloor: 0.0,
                rateBoost: 0.0,
                combinedFrac: 0.1,
                fanActualRPM: 1400,
                fanTargetRPM: 1400,
                appliedRPM: 1400,
                fanMode: 1,
                helperErr: nil
            ))
        }

        let content = try String(contentsOf: logFile, encoding: .utf8)
        let lines = content.split(separator: "\n")
        #expect(!lines.isEmpty)
        for line in lines {
            let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            #expect(obj?["profile"] as? String == "aggressiveBuild")
            #expect(obj?["fanActualRPM"] as? Double == 1400)
        }
        // 30 lines (~7.5 KB) must have triggered rotation at 4096 bytes
        #expect(FileManager.default.fileExists(atPath: logger.backupURL.path))
    }

    @Test("MonitorPreferences decodes legacy JSON without globalHotkeyEnabled and round-trips false")
    func testMonitorPreferencesBackwardCompatibility() throws {
        let legacyJSON = """
        {
          "profileMode": "balanced",
          "manualTargetsRPM": {},
          "customCurve": {
            "points": [{"celsius": 50, "speedFraction": 0.2}, {"celsius": 85, "speedFraction": 1.0}],
            "usePCHIP": true,
            "loadFeedforwardEnabled": true,
            "cpuLoadThresholdPercent": 55,
            "gpuLoadThresholdPercent": 55,
            "loadSustainSeconds": 4,
            "loadMinFloorFraction": 0.35,
            "loadMaxFloorFraction": 0.5,
            "rateBoostEnabled": true,
            "cooldownSeconds": 15
          },
          "menuBarDisplay": {
            "showTemperature": true,
            "showCPULoad": false,
            "showGPULoad": false,
            "showFanRPM": true
          },
          "pollingPolicy": {
            "acIntervalSeconds": 2,
            "batteryIntervalSeconds": 10
          }
        }
        """
        let decodedLegacy = try JSONDecoder().decode(MonitorPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.profileMode == .balanced)
        #expect(decodedLegacy.globalHotkeyEnabled == true)

        var updated = decodedLegacy
        updated.globalHotkeyEnabled = false
        let encoded = try JSONEncoder().encode(updated)
        let roundTripped = try JSONDecoder().decode(MonitorPreferences.self, from: encoded)
        #expect(roundTripped.globalHotkeyEnabled == false)
    }

    @Test("HardwarePoller recovers from a cached empty sensor discovery and flags the gap in telemetry")
    func testPollerRecoversFromEmptyDiscovery() async throws {
        // Discovery runs once while the SMC exposes no T* keys and caches an empty (complete) list.
        let transport = InMemorySMCTransport()
        let reader = HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource())
        #expect(try reader.discoverTemperatureKeys().isEmpty)
        #expect(reader.hasCompleteDiscovery == true)

        // Sensors become available afterwards (e.g. SMC finished initialising after boot).
        transport.set(key: "FNum", type: .ui8, bytes: [1])
        transport.setDouble(key: "F0Ac", type: .flt, value: 1000.0)
        transport.setDouble(key: "F0Mn", type: .flt, value: 1000.0)
        transport.setDouble(key: "F0Mx", type: .flt, value: 4900.0)
        transport.setDouble(key: "F0Tg", type: .flt, value: 1000.0)
        transport.set(key: "F0Md", type: .ui8, bytes: [0])
        transport.setDouble(key: "Tp01", type: .flt, value: 72.0)

        let poller = HardwarePoller(
            sensorReader: reader,
            loadSampler: SystemLoadSampler(
                cpuProvider: FixedCPUTickProvider(samples: [CPUTickSample(user: 100, system: 50, idle: 850, nice: 0)]),
                gpuProvider: FixedGPUProvider(percent: 10.0)
            ),
            powerSourceProvider: FixedPowerSourceProvider(source: .ac),
            commandClient: SpyFanCommandClient(),
            preferences: MonitorPreferences(profileMode: .aggressiveBuild)
        )

        let tick1 = await poller.pollOnce(now: 100.0)
        let tick2 = await poller.pollOnce(now: 102.0)
        #expect(tick1.primaryDieCelsius == nil)
        #expect(tick1.sensorWarning == HardwarePoller.noTemperatureSensorsWarning)
        #expect(tick2.sensorWarning == HardwarePoller.noTemperatureSensorsWarning)

        // Third consecutive empty read forces a rediscovery within the same tick.
        let tick3 = await poller.pollOnce(now: 104.0)
        #expect(tick3.primaryDieCelsius == 72.0)
        #expect(tick3.sensorWarning == nil)
    }

    @Test("HardwarePoller.handleSystemWake drops cached sensor discovery")
    func testWakeInvalidatesDiscovery() async throws {
        let transport = makeMockM4Transport(cpuTemp: 60.0)
        let reader = HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource())
        let poller = HardwarePoller(
            sensorReader: reader,
            powerSourceProvider: FixedPowerSourceProvider(source: .ac),
            preferences: MonitorPreferences(profileMode: .silent)
        )
        _ = await poller.pollOnce(now: 10.0)
        #expect(reader.hasCompleteDiscovery == true)
        await poller.handleSystemWake()
        #expect(reader.hasCompleteDiscovery == false)
    }

    @Test("TelemetryLogEntry encodes sensorWarn only when set")
    func testTelemetrySensorWarnField() throws {
        func entry(_ warn: String?) -> TelemetryLogEntry {
            TelemetryLogEntry(
                ts: "t", profile: "balanced", primaryC: nil, smoothedC: nil, rateCps: nil,
                cpuPct: nil, gpuPct: nil, curveFrac: nil, loadFloor: nil, rateBoost: nil,
                combinedFrac: nil, fanActualRPM: nil, fanTargetRPM: nil, appliedRPM: nil,
                fanMode: nil, helperErr: nil, sensorWarn: warn
            )
        }
        let withWarn = String(decoding: try JSONEncoder().encode(entry("noTemperatureSensors")), as: UTF8.self)
        let without = String(decoding: try JSONEncoder().encode(entry(nil)), as: UTF8.self)
        #expect(withWarn.contains("\"sensorWarn\":\"noTemperatureSensors\""))
        #expect(!without.contains("sensorWarn"))
    }
}
