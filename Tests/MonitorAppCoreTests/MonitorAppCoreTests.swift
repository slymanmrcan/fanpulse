import FanControlHelperCore
import Foundation
import HardwareSMC
import HardwareSensors
import HelperXPC
import LoadSampler
@testable import MonitorAppCore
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
    let beforeTargetReply = Mutex<(@Sendable () async -> Void)?>(nil)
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
        let callback = beforeTargetReply.withLock { $0 }
        await callback?()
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

/// Spy simulating an unreachable helper: calls either succeed, throw `connectionUnavailable`
/// immediately, or hang (like a `HelperXPCClient` request waiting out its timeout) until the test
/// releases them or `hangLimit` elapses, then throw a timeout.
private final class FlakyFanCommandClient: FanCommandClient, Sendable {
    enum Mode: Sendable { case healthy, failing, hanging }

    struct Log: Sendable {
        var mode: Mode = .healthy
        var hangReleased: Bool = false
        var setTargetsCalls: Int = 0
        var heartbeatCalls: Int = 0
        var restoreCalls: Int = 0
        var getStateCalls: Int = 0
        var activeHold: Bool = false
        var lastTargets: [Int: Double] = [:]

        var totalCalls: Int { setTargetsCalls + heartbeatCalls + restoreCalls + getStateCalls }
    }

    private let log = Mutex(Log())
    private let hangLimit: Duration

    init(mode: Mode, hangLimit: Duration = .seconds(3)) {
        self.hangLimit = hangLimit
        log.withLock { $0.mode = mode }
    }

    var snapshot: Log { log.withLock { $0 } }

    func setMode(_ mode: Mode) {
        log.withLock {
            $0.mode = mode
            $0.hangReleased = false
        }
    }

    func releaseHangingCalls() {
        log.withLock { $0.hangReleased = true }
    }

    private func gate(_ mode: Mode) async throws(HelperXPCError) {
        switch mode {
        case .healthy:
            return
        case .failing:
            throw .connectionUnavailable("Helper XPC request timed out after 25s")
        case .hanging:
            let clock = ContinuousClock()
            let deadline = clock.now + hangLimit
            while !log.withLock({ $0.hangReleased }) && clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            throw .connectionUnavailable("Helper XPC request timed out after 5s")
        }
    }

    private func state(_ l: Log) -> HelperStateSnapshot {
        HelperStateSnapshot(
            hasActiveHold: l.activeHold,
            ownerPID: l.activeHold ? 1234 : 0,
            appliedTargets: l.lastTargets,
            thermalFloorActive: false,
            thermalFloorMaxCelsius: nil,
            isSleeping: false,
            releasePending: false,
            lastError: nil,
            helperPID: 9999
        )
    }

    func setFanTargets(_ targets: [Int: Double]) async throws(HelperXPCError) -> HelperCommandResponse {
        let mode = log.withLock { l -> Mode in l.setTargetsCalls += 1; return l.mode }
        try await gate(mode)
        let s = log.withLock { l -> HelperStateSnapshot in
            l.activeHold = true
            l.lastTargets = targets
            return state(l)
        }
        return HelperCommandResponse(ok: true, appliedTargets: targets, state: s)
    }

    func heartbeat() async throws(HelperXPCError) -> HelperCommandResponse {
        let mode = log.withLock { l -> Mode in l.heartbeatCalls += 1; return l.mode }
        try await gate(mode)
        let s = log.withLock { state($0) }
        return HelperCommandResponse(ok: true, appliedTargets: s.appliedTargets, state: s)
    }

    func restoreAutomatic() async throws(HelperXPCError) -> HelperCommandResponse {
        let mode = log.withLock { l -> Mode in l.restoreCalls += 1; return l.mode }
        try await gate(mode)
        let s = log.withLock { l -> HelperStateSnapshot in
            l.activeHold = false
            l.lastTargets = [:]
            return state(l)
        }
        return HelperCommandResponse(ok: true, appliedTargets: [:], state: s)
    }

    func getHelperState() async throws(HelperXPCError) -> HelperStateSnapshot {
        let mode = log.withLock { l -> Mode in l.getStateCalls += 1; return l.mode }
        try await gate(mode)
        return log.withLock { state($0) }
    }

    func invalidate() {}
}

private func makeBreakerTestPoller(
    client: FlakyFanCommandClient,
    profile: ProfileMode = .aggressiveBuild
) -> (HardwarePoller, InMemorySMCTransport) {
    let transport = makeMockM4Transport(cpuTemp: 75.0, actualRPM: 1500.0)
    let poller = HardwarePoller(
        sensorReader: HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource()),
        loadSampler: SystemLoadSampler(
            cpuProvider: FixedCPUTickProvider(samples: [CPUTickSample(user: 10, system: 5, idle: 85, nice: 0)]),
            gpuProvider: FixedGPUProvider(percent: 0.0)
        ),
        powerSourceProvider: FixedPowerSourceProvider(source: .ac),
        commandClient: client,
        preferences: MonitorPreferences(profileMode: profile),
        heartbeatIntervalSeconds: 5.0
    )
    return (poller, transport)
}

/// Runs one tick and returns it with its wall-clock duration.
private func timedPoll(_ poller: HardwarePoller, now: TimeInterval) async -> (MonitorSnapshot, Duration) {
    let clock = ContinuousClock()
    let start = clock.now
    let snap = await poller.pollOnce(now: now)
    return (snap, clock.now - start)
}

@Suite("MonitorAppCore Tests")
struct MonitorAppCoreTests {
    @Test("An outstanding helper reply cannot move a peak into the next process sample")
    func peakBeforeHelperReply() async {
        let transport = makeMockM4Transport(cpuTemp: 86)
        let spy = SpyFanCommandClient()
        let reader = HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource())
        let poller = HardwarePoller(sensorReader: reader, commandClient: spy)
        let earlier = Mutex<Double?>(nil)
        spy.beforeTargetReply.withLock { callback in
            callback = { [weak poller] in
                transport.setDouble(key: "Tp01", type: .flt, value: 65)
                transport.setDouble(key: "Tg05", type: .flt, value: 61)
                let peak = await poller?.takeProcessSamples().first
                earlier.withLock { $0 = peak?.1 }
            }
        }
        _ = await poller.pollOnce(now: 10)
        let first = earlier.withLock { $0 }
        let next = await poller.takeProcessSamples().first
        #expect(first == 86)
        #expect(next?.1 == 65)
    }

    @Test("Wake requires a new command even if hardware still reports the last manual mode")
    func freshTargetsAfterWake() async {
        let spy = SpyFanCommandClient()
        let transport = makeMockM4Transport()
        let reader = HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource())
        let poller = HardwarePoller(sensorReader: reader, commandClient: spy,
                                    preferences: MonitorPreferences(profileMode: .manual))
        _ = await poller.pollOnce(now: 10)
        transport.set(key: "F0Md", type: .ui8, bytes: [1])
        await poller.handleSystemWake()
        _ = await poller.pollOnce(now: 20)
        #expect(spy.snapshot.setTargetsCalls.count == 2)
        #expect(spy.snapshot.heartbeatCount == 0)
    }

    @Test("Unreadable fan count does not confirm fanless hardware")
    func unknownFanCount() async {
        let transport = InMemorySMCTransport()
        transport.setDouble(key: "Tp01", type: .flt, value: 101)
        let reader = HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource())
        let snapshot = await HardwarePoller(sensorReader: reader).pollOnce()
        #expect(snapshot.sensorWarning == "invalidFanTelemetry")
        #expect(snapshot.thermalWarning)
    }

    @Test("Critical readings still warn without usable fan limits", arguments: [true, false])
    func warningWithoutFans(fanless: Bool) async {
        let transport = makeMockM4Transport(cpuTemp: 101)
        if fanless {
            transport.set(key: "FNum", type: .ui8, bytes: [0])
        } else {
            transport.setDouble(key: "F0Mx", type: .flt, value: 0)
        }
        let spy = SpyFanCommandClient()
        let reader = HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource())
        let poller = HardwarePoller(sensorReader: reader, commandClient: spy)
        let hot = await poller.pollOnce(now: 10)
        #expect(hot.primaryDieCelsius == 101)
        #expect(hot.thermalWarning)
        #expect(!hot.silentCoolingRequested)
        #expect(hot.sensorWarning == (fanless ? nil : "invalidFanTelemetry"))
        transport.setDouble(key: "Tp01", type: .flt, value: 92)
        transport.setDouble(key: "Tg05", type: .flt, value: 88)
        #expect(await poller.pollOnce(now: 12).thermalWarning)
        transport.setDouble(key: "Tp01", type: .flt, value: 89)
        #expect(await !poller.pollOnce(now: 14).thermalWarning)
        #expect(spy.snapshot.setTargetsCalls.isEmpty)
    }

    @Test("Silent checks battery and storage before a hold even with the panel closed",
          arguments: ["TB0T", "TH0a"])
    func silentBackgroundEmergency(key: String) async {
        let transport = makeMockM4Transport(cpuTemp: 60)
        transport.setDouble(key: key, type: .flt, value: key == "TB0T" ? 56 : 76)
        let reader = HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource())
        let poller = HardwarePoller(sensorReader: reader, commandClient: SpyFanCommandClient())
        let closed = await poller.pollOnce(now: 10)
        #expect(closed.thermalWarning)
        #expect(closed.appliedTargetsRPM[0] == 4900)
        await poller.setPopoverVisible(true)
        #expect(await poller.pollOnce(now: 12).thermalWarning)
    }

    @Test("Legacy Silent stays automatic until an explicit profile selection")
    func legacySilent() async throws {
        let old = Data(#"{"profileMode":"silent"}"#.utf8)
        let prefs = try JSONDecoder().decode(MonitorPreferences.self, from: old)
        let spy = SpyFanCommandClient()
        let reader = HardwareSensorReader(smc: SMCClient(transport: makeMockM4Transport(cpuTemp: 70)), hid: EmptyHIDSource())
        let poller = HardwarePoller(sensorReader: reader, commandClient: spy, preferences: prefs)
        _ = await poller.pollOnce(now: 10)
        #expect(spy.snapshot.setTargetsCalls.isEmpty)
        #expect(prefs.automaticOnly)
        let selected = MonitorPreferences(profileMode: .silent)
        let saved = try JSONEncoder().encode(selected)
        await poller.updatePreferences(try JSONDecoder().decode(MonitorPreferences.self, from: saved))
        _ = await poller.pollOnce(now: 12)
        #expect(spy.snapshot.setTargetsCalls.count == 1)
    }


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

    @Test("Silent requests maximum on the first 85 °C sample and reports critical peaks separately")
    func silentThermalWarning() async {
        let transport = makeMockM4Transport(cpuTemp: 66)
        let spy = SpyFanCommandClient()
        let poller = HardwarePoller(
            sensorReader: HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource()),
            commandClient: spy,
            preferences: MonitorPreferences(profileMode: .silent)
        )
        let normal = await poller.pollOnce(now: 100)
        #expect(normal.evaluation?.safetyDecision == .normal)
        #expect(normal.automaticControlConfirmed)
        #expect(spy.snapshot.setTargetsCalls.isEmpty)
        transport.setDouble(key: "Tp01", type: .flt, value: 70)
        let start = await poller.pollOnce(now: 100.5)
        #expect(start.appliedTargetsRPM[0] == 1585)
        transport.setDouble(key: "Tp01", type: .flt, value: 85)
        let maximum = await poller.pollOnce(now: 101)
        #expect(maximum.appliedTargetsRPM[0] == 4900)
        #expect(maximum.silentCoolingRequested)
        #expect(!maximum.silentHandoffWarning)
        #expect(!maximum.thermalWarning)
        transport.setDouble(key: "F0Ac", type: .flt, value: 4900)
        transport.set(key: "F0Md", type: .ui8, bytes: [1])
        for (index, celsius) in [98.6, 101.1, 90.7, 108.0, 90.0].enumerated() {
            transport.setDouble(key: "Tp01", type: .flt, value: celsius)
            let hot = await poller.pollOnce(now: 102 + 2 * Double(index))
            #expect(hot.evaluation?.safetyDecision == .emergencyMax(reasons: [.dieCritical]))
            #expect(hot.appliedTargetsRPM[0] == 4900)
            #expect(hot.thermalWarning)
            #expect(!hot.automaticControlConfirmed)
        }
        transport.setDouble(key: "Tp01", type: .flt, value: 89.9)
        let cool = await poller.pollOnce(now: 112)
        #expect(!cool.thermalWarning)
        #expect(cool.evaluation?.safetyDecision == .normal)
        #expect(cool.appliedTargetsRPM[0] == 4900)
        transport.setDouble(key: "Tp01", type: .flt, value: 66)
        let idle = await poller.pollOnce(now: 114)
        #expect(idle.evaluation?.action == .releaseToAutomatic(reason: .silentProfile))
        #expect(spy.snapshot.restoreCount == 1)
    }

    @Test("Silent retries a lost restore after helper recovery even if the menu has no metrics")
    func silentReleaseAfterConnectionLoss() async {
        let client = FlakyFanCommandClient(mode: .healthy)
        let (poller, transport) = makeBreakerTestPoller(client: client, profile: .manual)
        _ = await poller.pollOnce(now: 100)
        transport.setDouble(key: "Tp01", type: .flt, value: 60)
        transport.setDouble(key: "Tg05", type: .flt, value: 55)
        transport.set(key: "F0Md", type: .ui8, bytes: [1])
        client.setMode(.failing)
        await poller.updatePreferences(MonitorPreferences(
            profileMode: .silent,
            menuBarDisplay: MenuBarDisplayOptions(showTemperature: false, showFanRPM: false)
        ))
        #expect(client.snapshot.restoreCalls == 1)
        #expect(await poller.currentEffectivePollInterval() != nil)
        let pending = await poller.pollOnce(now: 102)
        #expect(pending.silentHandoffWarning)
        #expect(pending.appliedTargetsRPM.isEmpty)
        #expect(client.snapshot.restoreCalls == 1)
        client.setMode(.healthy)
        _ = await poller.pollOnce(now: 110)
        await poller.waitForHelperProbe()
        let stillManual = await poller.pollOnce(now: 112)
        #expect(stillManual.silentHandoffWarning)
        #expect(client.snapshot.restoreCalls == 2)
        #expect(!client.snapshot.activeHold)
        transport.set(key: "F0Md", type: .ui8, bytes: [0])
        let automatic = await poller.pollOnce(now: 114)
        #expect(automatic.automaticControlConfirmed)
        #expect(!automatic.silentHandoffWarning)
        #expect(client.snapshot.setTargetsCalls == 1)
        #expect(client.snapshot.heartbeatCalls == 0)
        #expect(client.snapshot.restoreCalls == 2)
    }

    @Test("Silent follows the hottest GPU, releases even while hot on lock and resumes after unlock")
    func silentLockAndResume() async {
        let transport = makeMockM4Transport(cpuTemp: 50)
        transport.setDouble(key: "Tg05", type: .flt, value: 85)
        let client = SpyFanCommandClient()
        let prefs = MonitorPreferences(
            profileMode: .silent,
            menuBarDisplay: MenuBarDisplayOptions(showTemperature: false, showFanRPM: false)
        )
        let poller = HardwarePoller(
            sensorReader: HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource()),
            powerSourceProvider: FixedPowerSourceProvider(source: .battery),
            commandClient: client, preferences: prefs
        )
        #expect(await poller.currentEffectivePollInterval() == 2)
        #expect(await poller.pollOnce(now: 100).appliedTargetsRPM == [0: 4900])
        var suspended = prefs
        suspended.automaticOnly = true
        await poller.updatePreferences(suspended)
        #expect(client.snapshot.restoreCount == 1)
        #expect(!client.snapshot.activeHold)
        await poller.handleSystemWake()
        transport.setDouble(key: "Tg05", type: .flt, value: 101)
        let locked = await poller.pollOnce(now: 108)
        #expect(locked.thermalWarning)
        #expect(locked.automaticControlConfirmed)
        #expect(!locked.silentCoolingRequested)
        #expect(client.snapshot.setTargetsCalls.count == 1)
        await poller.updatePreferences(prefs)
        #expect(await poller.pollOnce(now: 110).appliedTargetsRPM == [0: 4900])
        #expect(client.snapshot.setTargetsCalls.count == 2)
    }

    @Test("Silent warns when the helper cannot apply cooling")
    func silentUnconfirmedCooling() async {
        let client = FlakyFanCommandClient(mode: .failing)
        let (poller, transport) = makeBreakerTestPoller(client: client, profile: .silent)
        transport.setDouble(key: "Tp01", type: .flt, value: 101.1)
        let snapshot = await poller.pollOnce(now: 100)
        #expect(snapshot.silentCoolingRequested)
        #expect(snapshot.appliedTargetsRPM.isEmpty)
        #expect(snapshot.silentHandoffWarning)
        #expect(snapshot.thermalWarning)
        #expect(snapshot.helperError != nil)
    }

    @Test("Silent releases a leftover manual mode or Ftst lock through the helper without setting RPM",
          arguments: ["F0Md", "Ftst"])
    func silentOrphanedControl(key: String) async throws {
        let transport = makeMockM4Transport(cpuTemp: 65)
        transport.set(key: key, type: .ui8, bytes: [1])
        let smc = SMCClient(transport: transport)
        let reader = HardwareSensorReader(smc: smc, hid: EmptyHIDSource())
        let controller = HelperController(
            smcClient: smc, handoff: FanHandoff(client: smc),
            thermalSource: LiveThermalFloorTemperatureSource(reader: reader)
        )
        let server = try HelperXPCServer(anonymousWithSigningMode: .insecureAnonymousTestingOnly, controller: controller)
        server.resume()
        defer { server.invalidate() }
        let client = LiveFanCommandClient(client: try HelperXPCClient(endpoint: server.endpoint))
        let poller = HardwarePoller(sensorReader: reader, commandClient: client)
        let first = await poller.pollOnce(now: 100)
        #expect(first.appliedTargetsRPM.isEmpty)
        #expect(first.automaticControlConfirmed)
        #expect(try smc.readUInt(key: key) == 0)
        #expect(!transport.writeLog.isEmpty)
        #expect(transport.writeLog.allSatisfy { ($0.key == "F0Md" || $0.key == "Ftst") && $0.bytes == [0] })
        transport.clearWriteLog()
        _ = await poller.pollOnce(now: 102)
        _ = await poller.pollOnce(now: 112)
        #expect(transport.writeLog.isEmpty)
    }

    @Test("Lock ends the client session while an existing root emergency cools down")
    func silentDuringRootEmergency() async throws {
        let transport = makeMockM4Transport(cpuTemp: 70)
        let smc = SMCClient(transport: transport)
        let reader = HardwareSensorReader(smc: smc, hid: EmptyHIDSource())
        let controller = HelperController(
            smcClient: smc, handoff: FanHandoff(client: smc),
            thermalSource: LiveThermalFloorTemperatureSource(reader: reader)
        )
        let server = try HelperXPCServer(anonymousWithSigningMode: .insecureAnonymousTestingOnly, controller: controller)
        server.resume()
        defer { server.invalidate() }
        let client = LiveFanCommandClient(client: try HelperXPCClient(endpoint: server.endpoint))
        let poller = HardwarePoller(sensorReader: reader, commandClient: client,
                                    preferences: MonitorPreferences(profileMode: .manual, manualTargetsRPM: [0: 2200]))
        _ = await poller.pollOnce(now: 100)
        transport.setDouble(key: "Tp01", type: .flt, value: 101)
        #expect(controller.thermalFloorTick() == .engageEmergencyMax(maxCelsius: 101))
        transport.clearWriteLog()
        var locked = MonitorPreferences(profileMode: .silent)
        locked.automaticOnly = true
        await poller.updatePreferences(locked)
        let hot = await poller.pollOnce(now: 102)
        #expect(hot.helperState?.hasActiveHold == false)
        #expect(hot.helperState?.thermalFloorActive == true)
        #expect(!hot.automaticControlConfirmed)
        #expect(hot.appliedTargetsRPM.isEmpty)
        #expect(transport.writeLog.isEmpty)
        transport.setDouble(key: "Tp01", type: .flt, value: 89)
        #expect(controller.thermalFloorTick() == .clearEmergency(maxCelsius: 89))
        let cool = await poller.pollOnce(now: 104)
        #expect(cool.helperState?.thermalFloorActive == false)
        #expect(cool.automaticControlConfirmed)
        #expect(cool.fanSystem.fans.first?.mode == 0)
        #expect(transport.writeLog == [.init(key: "F0Md", bytes: [0])])
    }

    @Test("Silent checks all fans and only accepts mode 3 on an uppercase Md key")
    func silentModeReadback() async {
        let transport = makeMockM4Transport()
        let spy = SpyFanCommandClient()
        let poller = HardwarePoller(
            sensorReader: HardwareSensorReader(smc: SMCClient(transport: transport), hid: EmptyHIDSource()),
            commandClient: spy
        )
        transport.set(key: "F0Md", type: .ui8, bytes: [3])
        #expect(await poller.pollOnce(now: 100).automaticControlConfirmed)
        transport.set(key: "FNum", type: .ui8, bytes: [2])
        #expect(await poller.pollOnce(now: 102).silentHandoffWarning)
        transport.set(key: "F1md", type: .ui8, bytes: [3])
        #expect(await poller.pollOnce(now: 104).silentHandoffWarning)
        transport.set(key: "F1md", type: .ui8, bytes: [1])
        #expect(await poller.pollOnce(now: 106).silentHandoffWarning)
        // No repeated writes against a new controller after a verified release.
        #expect(spy.snapshot.restoreCount == 0)
        await poller.updatePreferences(MonitorPreferences(profileMode: .silent))
        #expect(await poller.pollOnce(now: 108).silentHandoffWarning)
        #expect(spy.snapshot.restoreCount == 1)
        transport.set(key: "F1md", type: .ui8, bytes: [0])
        #expect(await poller.pollOnce(now: 110).automaticControlConfirmed)
        #expect(spy.snapshot.setTargetsCalls.isEmpty)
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

    @Test("XPC circuit breaker: ticks never wait on an unreachable helper during backoff, control resumes after recovery")
    func testXPCCircuitBreakerSkipsBlockedHelperAndRecovers() async {
        let spy = FlakyFanCommandClient(mode: .failing)
        let (poller, transport) = makeBreakerTestPoller(client: spy)

        // Tick 1: setFanTargets fails with a connection timeout -> breaker opens for 10s.
        let snap1 = await poller.pollOnce(now: 100.0)
        #expect(spy.snapshot.setTargetsCalls == 1)
        #expect(snap1.helperError?.localizedCaseInsensitiveContains("unavailable") == true)
        // MonitorAppState.autoReconcileHelperIfNeeded trigger: helperState == nil && error mentions "unavailable".
        #expect(snap1.helperState == nil)
        #expect(await poller.xpcBackoffUntil == 110.0)
        #expect(await poller.isHelperXPCSuspended(now: 105.0))

        // Helper now hangs: any XPC call the tick awaited would take ~3s.
        spy.setMode(.hanging)
        let callsBefore = spy.snapshot.totalCalls
        transport.setDouble(key: "Tp01", type: .flt, value: 80.0)
        for t in stride(from: 102.0, through: 108.0, by: 2.0) {
            let (snap, elapsed) = await timedPoll(poller, now: t)
            #expect(elapsed < .milliseconds(500), "tick at t=\(t) waited on XPC (\(elapsed))")
            // Sensors keep polling at the normal cadence, the error stays visible.
            #expect(snap.primaryDieCelsius == 80.0)
            #expect(snap.helperError?.localizedCaseInsensitiveContains("unavailable") == true)
            #expect(snap.helperState == nil)
        }
        #expect(spy.snapshot.totalCalls == callsBefore)

        // Backoff elapsed: one background probe starts, but the tick still does not wait for it.
        let (_, probeTick) = await timedPoll(poller, now: 110.0)
        #expect(probeTick < .milliseconds(500))
        // The poll can return before the background probe starts.
        let deadline = ContinuousClock.now + .milliseconds(500)
        while spy.snapshot.getStateCalls == 0 && ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(spy.snapshot.getStateCalls == 1)
        #expect(spy.snapshot.setTargetsCalls == 1)
        let (_, secondProbeTick) = await timedPoll(poller, now: 112.0)
        #expect(secondProbeTick < .milliseconds(500))
        #expect(spy.snapshot.getStateCalls == 1, "only one probe in flight at a time")

        // Probe times out -> backoff doubles to 20s from the probe start.
        spy.releaseHangingCalls()
        await poller.waitForHelperProbe()
        #expect(await poller.xpcConsecutiveFailures == 2)
        #expect(await poller.xpcBackoffUntil == 130.0)

        // Helper comes back. Still inside the backoff window: nothing is sent.
        spy.setMode(.healthy)
        _ = await poller.pollOnce(now: 120.0)
        #expect(spy.snapshot.getStateCalls == 1)
        #expect(spy.snapshot.setTargetsCalls == 1)

        // Window elapsed: probe succeeds -> breaker closes and the error clears.
        _ = await poller.pollOnce(now: 130.0)
        await poller.waitForHelperProbe()
        #expect(spy.snapshot.getStateCalls == 2)
        #expect(await poller.xpcBackoffUntil == nil)
        #expect(await poller.xpcConsecutiveFailures == 0)

        // Next tick re-establishes control with a fresh target write.
        let resumed = await poller.pollOnce(now: 132.0)
        #expect(spy.snapshot.setTargetsCalls == 2)
        #expect(resumed.helperError == nil)
        #expect(resumed.helperState?.hasActiveHold == true)
        #expect((resumed.appliedTargetsRPM[0] ?? 0) > 0)

        // Steady state: heartbeats flow again on the normal 5s cadence.
        _ = await poller.pollOnce(now: 138.0)
        #expect(spy.snapshot.heartbeatCalls >= 1 || spy.snapshot.setTargetsCalls >= 3)
    }

    @Test("XPC circuit breaker: refreshHelperState recovery, Silent release and shutdown behaviour while suspended")
    func testXPCCircuitBreakerRefreshSilentAndShutdown() async {
        let spy = FlakyFanCommandClient(mode: .failing)
        let (poller, _) = makeBreakerTestPoller(client: spy)

        _ = await poller.pollOnce(now: 10.0)
        #expect(await poller.isHelperXPCSuspended(now: 11.0))

        // Switching to Silent during backoff must not block on restoreAutomatic.
        spy.setMode(.hanging)
        var silent = MonitorPreferences(profileMode: .silent)
        silent.menuBarDisplay = MenuBarDisplayOptions(showTemperature: true, showFanRPM: false)
        let clock = ContinuousClock()
        let start = clock.now
        await poller.updatePreferences(silent)
        #expect(clock.now - start < .milliseconds(500))
        #expect(spy.snapshot.restoreCalls == 0)

        // A successful refreshHelperState (Helper Status panel / auto-reconcile) closes the breaker.
        spy.setMode(.healthy)
        let state = await poller.refreshHelperState()
        #expect(state != nil)
        #expect(await poller.xpcBackoffUntil == nil)
        #expect(await poller.currentHelperError() == nil)

        // A failed refreshHelperState re-opens it.
        spy.setMode(.failing)
        #expect(await poller.refreshHelperState() == nil)
        #expect(await poller.xpcBackoffUntil != nil)

        // gracefulShutdown always attempts the release, even while suspended.
        await poller.gracefulShutdown()
        #expect(spy.snapshot.restoreCalls == 1)
    }

    @Test("XPC circuit breaker: backoff grows 10s -> 60s cap and only connection failures trip it")
    func testXPCCircuitBreakerBackoffSchedule() {
        #expect(HardwarePoller.backoffSeconds(forConsecutiveFailures: 1) == 10.0)
        #expect(HardwarePoller.backoffSeconds(forConsecutiveFailures: 2) == 20.0)
        #expect(HardwarePoller.backoffSeconds(forConsecutiveFailures: 3) == 40.0)
        #expect(HardwarePoller.backoffSeconds(forConsecutiveFailures: 4) == 60.0)
        #expect(HardwarePoller.backoffSeconds(forConsecutiveFailures: 50) == 60.0)

        #expect(HardwarePoller.isConnectionFailure(.connectionUnavailable("Helper XPC request timed out after 25s")))
        #expect(!HardwarePoller.isConnectionFailure(.malformedResponse))
        #expect(!HardwarePoller.isConnectionFailure(.remoteError(code: .handoffFailed, message: "x")))
        #expect(!HardwarePoller.isConnectionFailure(.protocolVersionMismatch(expected: 1, actual: 2)))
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

        // Silent stays responsive even when the battery polling preference is slow.
        let silentPoller = HardwarePoller(
            sensorReader: reader,
            powerSourceProvider: FixedPowerSourceProvider(source: .battery),
            preferences: MonitorPreferences(
                profileMode: .silent,
                menuBarDisplay: MenuBarDisplayOptions(showTemperature: true, showFanRPM: false),
                pollingPolicy: PollingIntervalPolicy(acIntervalSeconds: 2.0, batteryIntervalSeconds: 10.0)
            )
        )
        #expect(await silentPoller.currentEffectivePollInterval() == 2.0)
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
        #expect(!decodedLegacy.automaticOnly)

        var updated = decodedLegacy
        updated.globalHotkeyEnabled = false
        updated.profileMode = .silent
        updated.automaticOnly = true
        let encoded = try JSONEncoder().encode(updated)
        let roundTripped = try JSONDecoder().decode(MonitorPreferences.self, from: encoded)
        #expect(roundTripped.globalHotkeyEnabled == false)
        #expect(roundTripped.automaticOnly)
        #expect(roundTripped.resolvedThermalProfile().config.isAutomaticOnly)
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

    // MARK: - Fan safety regressions (docs/SAFETY-FIXES.tr.md)

    @Test("Loss of the fan inventory releases the last hold", arguments: [ProfileMode.manual, .aggressiveBuild])
    func auditFanLoss(profile: ProfileMode) async {
        let client = FlakyFanCommandClient(mode: .healthy)
        let (poller, transport) = makeBreakerTestPoller(client: client, profile: profile)
        _ = await poller.pollOnce(now: 100)
        #expect(client.snapshot.activeHold)
        transport.set(key: "FNum", type: .ui8, bytes: [0])
        let lost = await poller.pollOnce(now: 106)
        #expect(lost.sensorWarning == "invalidFanTelemetry")
        #expect(lost.appliedTargetsRPM.isEmpty)
        #expect(client.snapshot.heartbeatCalls == 0)
        #expect(client.snapshot.restoreCalls == 1)
        #expect(!client.snapshot.activeHold)
        transport.set(key: "FNum", type: .ui8, bytes: [1])
        let recovered = await poller.pollOnce(now: 112)
        #expect(recovered.sensorWarning == nil)
        #expect(!recovered.appliedTargetsRPM.isEmpty)
    }

    @Test("An unreachable helper cannot confirm any new applied RPM")
    func auditUnconfirmedTargets() async {
        let client = FlakyFanCommandClient(mode: .failing)
        let (poller, _) = makeBreakerTestPoller(client: client)
        let snapshot = await poller.pollOnce(now: 100)
        #expect(snapshot.helperError != nil)
        #expect(snapshot.appliedTargetsRPM.isEmpty)
    }

    @Test("Invalid maximum RPM must not produce a lower fan target", arguments: [ProfileMode.manual, .aggressiveBuild])
    func auditInvalidBounds(profile: ProfileMode) async {
        let client = FlakyFanCommandClient(mode: .healthy)
        let (poller, transport) = makeBreakerTestPoller(client: client, profile: profile)
        _ = await poller.pollOnce(now: 100)
        #expect(client.snapshot.activeHold)
        transport.setDouble(key: "F0Mx", type: .flt, value: 0)
        transport.setDouble(key: "Tp01", type: .flt, value: 96)
        let snapshot = await poller.pollOnce(now: 106)
        #expect(snapshot.primaryDieCelsius == 96)
        #expect(client.snapshot.setTargetsCalls == 1)
        #expect(!client.snapshot.activeHold)
    }

    @Test("A delayed takeover reply cannot rearm control after a lock")
    func silentDuringTakeover() async {
        let spy = SpyFanCommandClient()
        let reader = HardwareSensorReader(smc: SMCClient(transport: makeMockM4Transport()), hid: EmptyHIDSource())
        let poller = HardwarePoller(sensorReader: reader, commandClient: spy,
                                    preferences: MonitorPreferences(profileMode: .manual))
        spy.beforeTargetReply.withLock { callback in
            callback = { [weak poller] in
                await poller?.updatePreferences(MonitorPreferences(profileMode: .silent))
            }
        }
        let late = await poller.pollOnce(now: 100)
        #expect(late.profileMode == .silent)
        #expect(late.appliedTargetsRPM.isEmpty)
        #expect(spy.snapshot.restoreCount >= 1)
        #expect(!spy.snapshot.activeHold)
        await poller.handleSystemWake()
        _ = await poller.pollOnce(now: 120)
        #expect(spy.snapshot.setTargetsCalls.count == 1)
        #expect(spy.snapshot.heartbeatCount == 0)
    }

    @Test("Sustained RPM drift stops active profiles until explicit reselection", arguments: [ProfileMode.aggressiveBuild, .manual, .silent])
    func persistentFanSpeedFault(profile: ProfileMode) async {
        let client = FlakyFanCommandClient(mode: .healthy)
        let (poller, transport) = makeBreakerTestPoller(client: client, profile: profile)
        transport.setDouble(key: "F0Ac", type: .flt, value: 0)
        let initial = await poller.pollOnce(now: 100)
        #expect(initial.fanSpeedFault == nil)
        for t in [102.0, 104, 106, 108, 110] {
            let snapshot = await poller.pollOnce(now: t)
            #expect(snapshot.fanSpeedFault == nil)
            #expect(client.snapshot.activeHold)
        }
        let fault = await poller.pollOnce(now: 112)
        #expect(fault.fanSpeedFault?.index == 0)
        #expect(fault.fanSpeedFault?.actualRPM == 0)
        #expect(fault.sensorWarning == "fanSpeedMismatch")
        #expect(fault.appliedTargetsRPM.isEmpty)
        #expect(fault.profileMode == .silent)
        #expect(client.snapshot.restoreCalls == 1)
        #expect(!client.snapshot.activeHold)
        let calls = client.snapshot.totalCalls
        await poller.handleSystemWake()
        transport.setDouble(key: "F0Ac", type: .flt, value: 1000)
        _ = await poller.pollOnce(now: 130)
        #expect(client.snapshot.totalCalls == calls)
        await poller.updatePreferences(MonitorPreferences(profileMode: .manual))
        _ = await poller.pollOnce(now: 132)
        #expect(client.snapshot.activeHold)
    }

    @Test("Healthy readings, wake and gaps break a sequence of RPM mismatches")
    func intermittentFanSpeedFault() async {
        let client = FlakyFanCommandClient(mode: .healthy)
        let (poller, transport) = makeBreakerTestPoller(client: client, profile: .manual)
        await poller.updatePreferences(MonitorPreferences(profileMode: .manual, manualTargetsRPM: [0: 3000]))
        for t in [100.0, 102, 107, 111, 115, 120, 160, 165] {
            transport.setDouble(key: "F0Ac", type: .flt, value: t == 111 ? 2400 : 2000)
            #expect(await poller.pollOnce(now: t).fanSpeedFault == nil)
        }
        await poller.handleSystemWake()
        #expect(await poller.pollOnce(now: 170).fanSpeedFault == nil)
        #expect(client.snapshot.activeHold)
        #expect(client.snapshot.restoreCalls == 0)
    }

    @Test("A second fan running too fast also triggers the safety stop")
    func multipleFanSpeedFault() async {
        let client = FlakyFanCommandClient(mode: .healthy)
        let (poller, transport) = makeBreakerTestPoller(client: client, profile: .manual)
        transport.set(key: "FNum", type: .ui8, bytes: [2])
        transport.setDouble(key: "F0Ac", type: .flt, value: 1000)
        transport.setDouble(key: "F1Ac", type: .flt, value: 1800)
        transport.setDouble(key: "F1Mn", type: .flt, value: 1000)
        transport.setDouble(key: "F1Mx", type: .flt, value: 4900)
        for t in [100.0, 105, 110] { _ = await poller.pollOnce(now: t) }
        let snapshot = await poller.pollOnce(now: 115)
        #expect(snapshot.fanSpeedFault == FanSpeedFault(index: 1, targetRPM: 1000, actualRPM: 1800))
        #expect(!client.snapshot.activeHold)
    }
}
