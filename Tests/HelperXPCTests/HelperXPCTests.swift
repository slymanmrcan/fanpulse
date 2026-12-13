import FanControlHelperCore
import Foundation
import HardwareSMC
import HardwareSensors
import HelperXPC
import Synchronization
import Testing
import ThermalControlCore

/// Mock thermal source that counts every read so we can assert **0 reads when idle**.
private final class CountingThermalSource: ThermalFloorTemperatureSource, Sendable {
    private struct State: Sendable {
        var celsius: Double?
        var readCount: Int = 0
    }

    private let state: Mutex<State>

    init(initialCelsius: Double? = 55.0) {
        self.state = Mutex(State(celsius: initialCelsius, readCount: 0))
    }

    var readCount: Int {
        state.withLock { $0.readCount }
    }

    func setCelsius(_ value: Double?) {
        state.withLock { $0.celsius = value }
    }

    func readCriticalMaxCelsius() -> Double? {
        state.withLock { s in
            s.readCount += 1
            return s.celsius
        }
    }
}

@Suite("HelperXPC & FanControlHelper Tests")
struct HelperXPCTests {

    // MARK: - Helpers

    private func makeM4Transport(
        fanCount: Int = 1,
        minRPM: Double = 1000.0,
        maxRPM: Double = 4900.0,
        includeFtst: Bool = true
    ) -> InMemorySMCTransport {
        let transport = InMemorySMCTransport(allowWrites: true)
        transport.set(key: "FNum", type: .ui8, bytes: [UInt8(fanCount)])
        for i in 0..<fanCount {
            transport.setDouble(key: "F\(i)Mn", type: .flt, value: minRPM)
            transport.setDouble(key: "F\(i)Mx", type: .flt, value: maxRPM)
            transport.setDouble(key: "F\(i)Ac", type: .flt, value: minRPM)
            transport.setDouble(key: "F\(i)Tg", type: .flt, value: minRPM)
            transport.set(key: "F\(i)Md", type: .ui8, bytes: [0])
        }
        if includeFtst {
            transport.set(key: "Ftst", type: .ui8, bytes: [0])
        }
        return transport
    }

    private func makeTestHarness(
        transport: InMemorySMCTransport? = nil,
        clock: any HandoffClock = VirtualHandoffClock(),
        thermalSource: CountingThermalSource = CountingThermalSource(initialCelsius: 55.0),
        config: HelperController.Config = HelperController.Config(),
        onWakeInvalidate: (@Sendable () -> Void)? = nil,
        wakeScheduler: (@Sendable (Double, @escaping @Sendable () -> Void) -> Void)? = nil
    ) throws -> (
        transport: InMemorySMCTransport,
        clientSMC: SMCClient,
        handoff: FanHandoff,
        controller: HelperController,
        server: HelperXPCServer
    ) {
        let t = transport ?? makeM4Transport()
        let smc = SMCClient(transport: t)
        let handoff = FanHandoff(client: smc, clock: clock)
        let controller = HelperController(
            smcClient: smc,
            handoff: handoff,
            thermalSource: thermalSource,
            clock: clock,
            config: config,
            onWakeInvalidateSensors: onWakeInvalidate,
            wakeScheduler: wakeScheduler
        )
        let server = try HelperXPCServer(
            anonymousWithSigningMode: .insecureAnonymousTestingOnly,
            controller: controller
        )
        server.resume()
        return (t, smc, handoff, controller, server)
    }

    // MARK: - 1. Code Signing Policy Validation

    @Test("CodeSigningPolicy builds and validates Developer ID and ad-hoc cdhash requirements")
    func codeSigningPolicyValid() throws {
        let devPolicy = CodeSigningPolicy.developerID(
            bundleIdentifier: "com.fanpulse.app",
            teamID: "AB12CD34EF"
        )
        let devReq = try devPolicy.requirementString()
        #expect(devReq == #"anchor apple generic and identifier "com.fanpulse.app" and certificate leaf[subject.OU] = "AB12CD34EF""#)
        try CodeSigningPolicy.validateRequirementString(devReq)

        let validHash = "0123456789abcdef0123456789abcdef01234567"
        let adHocPolicy = CodeSigningPolicy.adHocPinned(
            bundleIdentifier: "com.fanpulse.app",
            cdhashHex: validHash.uppercased()
        )
        let adHocReq = try adHocPolicy.requirementString()
        #expect(adHocReq == #"identifier "com.fanpulse.app" and cdhash H"0123456789abcdef0123456789abcdef01234567""#)
        try CodeSigningPolicy.validateRequirementString(adHocReq)
    }

    @Test("CodeSigningPolicy rejects identifier-only, logical OR injection, and malformed tokens (fail-closed)")
    func codeSigningPolicyRejectsWeakOrInjected() {
        let invalidRequirements = [
            "",
            "   ",
            #"identifier "com.fanpulse.app""#,
            #"identifier "com.fanpulse.app" or identifier "evil.app""#,
            #"identifier "com.fanpulse.app" || cdhash H"0123456789abcdef0123456789abcdef01234567""#,
            #"identifier "com.fanpulse.app" and cdhash H"zzzz""#,
            #"identifier "com.fanpulse.app" and cdhash H"0123456789abcdef""#,
            #"anchor apple generic and identifier "com.fanpulse.app" and certificate leaf[subject.OU] = "SHORT""#,
            #"anchor apple generic and identifier "com.fanpulse.app" and certificate leaf[subject.OU] = "lowercase1""#,
            #"identifier "bad" and cdhash H"0123456789abcdef0123456789abcdef01234567""#,
            #"identifier "com.fanpulse.app" /* comment */ and cdhash H"0123456789abcdef0123456789abcdef01234567""#,
            #"identifier "com.fanpulse.app"; and cdhash H"0123456789abcdef0123456789abcdef01234567""#,
            "identifier \"com.fanpulse.app\"\nand cdhash H\"0123456789abcdef0123456789abcdef01234567\"",
        ]

        for req in invalidRequirements {
            #expect(throws: HelperXPCError.self) {
                try CodeSigningPolicy.validateRequirementString(req)
            }
        }
    }

    // MARK: - 2. Plain Property-List Serialization

    @Test("HelperStateSnapshot and HelperCommandResponse serialize strictly as plain property lists")
    func plainPlistSerializationRoundTrip() {
        let snapshot = HelperStateSnapshot(
            protocolVersion: 1,
            hasActiveHold: true,
            ownerPID: 4242,
            appliedTargets: [0: 3200.0, 1: 3400.0],
            thermalFloorActive: false,
            thermalFloorMaxCelsius: 68.5,
            isSleeping: false,
            releasePending: false,
            isTerminating: false,
            lastError: nil,
            helperPID: 100
        )

        let stateDict = snapshot.toPlistDictionary()
        #expect(PropertyListSerialization.propertyList(stateDict, isValidFor: .binary))
        #expect(HelperStateSnapshot(plistDictionary: stateDict) == snapshot)

        let response = HelperCommandResponse(
            ok: true,
            appliedTargets: [0: 3200.0],
            errorCode: nil,
            errorMessage: nil,
            state: snapshot
        )
        let respDict = response.toPlistDictionary()
        #expect(PropertyListSerialization.propertyList(respDict, isValidFor: .binary))
        #expect(HelperCommandResponse(plistDictionary: respDict) == response)
    }

    // MARK: - 3. End-to-End Anonymous XPC Round-Trip

    @Test("Anonymous XPC round-trip: protocolVersion, clamped setFanTargets, heartbeat, getHelperState, restoreAutomatic")
    func anonymousXPCRoundTrip() async throws {
        let harness = try makeTestHarness()
        defer { harness.server.invalidate() }

        let client = try HelperXPCClient(endpoint: harness.server.endpoint)
        defer { client.invalidate() }

        let version = try await client.protocolVersion()
        #expect(version == HelperXPCConstants.protocolVersion)

        // Request 9999 RPM — helper must clamp to hardware max (4900 RPM)
        let setResp = try await client.setFanTargets([0: 9999.0])
        #expect(setResp.ok == true)
        #expect(setResp.appliedTargets[0] == 4900.0)
        #expect(setResp.state.hasActiveHold == true)
        #expect(try harness.clientSMC.readUInt(key: "Ftst", bypassInventory: true) == 1)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 1)
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 4900.0)

        let hbResp = try await client.heartbeat()
        #expect(hbResp.ok == true)

        let state = try await client.getHelperState()
        #expect(state.hasActiveHold == true)
        #expect(state.appliedTargets[0] == 4900.0)

        let restoreResp = try await client.restoreAutomatic()
        #expect(restoreResp.ok == true)
        #expect(restoreResp.state.hasActiveHold == false)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
        #expect(try harness.clientSMC.readUInt(key: "Ftst", bypassInventory: true) == 0)
    }

    // MARK: - 4. Single-Owner Session Enforcement

    @Test("Single-owner session rejects second XPC client until first releases")
    func singleOwnerEnforcement() async throws {
        let harness = try makeTestHarness()
        defer { harness.server.invalidate() }

        let clientA = try HelperXPCClient(endpoint: harness.server.endpoint)
        let clientB = try HelperXPCClient(endpoint: harness.server.endpoint)
        defer {
            clientA.invalidate()
            clientB.invalidate()
        }

        let respA = try await clientA.setFanTargets([0: 2500.0])
        #expect(respA.ok == true)

        // Client B cannot hijack control or restore automatic while Client A owns session
        let respB = try await clientB.setFanTargets([0: 4000.0])
        #expect(respB.ok == false)
        #expect(respB.errorCode == .sessionOwnedByAnotherClient)

        let restoreB = try await clientB.restoreAutomatic()
        #expect(restoreB.ok == false)
        #expect(restoreB.errorCode == .sessionOwnedByAnotherClient)

        // Hardware target remains Client A's 2500 RPM
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 2500.0)

        // After Client A releases, Client B can acquire cleanly
        let releaseA = try await clientA.restoreAutomatic()
        #expect(releaseA.ok == true)

        let respB2 = try await clientB.setFanTargets([0: 3500.0])
        #expect(respB2.ok == true)
        #expect(respB2.appliedTargets[0] == 3500.0)
    }

    // MARK: - 5. Client Crash / XPC Invalidation Recovery

    @Test("Client XPC invalidation immediately releases fans back to macOS automatic control")
    func clientInvalidationRestoresAutomatic() async throws {
        let harness = try makeTestHarness()
        defer { harness.server.invalidate() }

        let client = try HelperXPCClient(endpoint: harness.server.endpoint)
        let resp = try await client.setFanTargets([0: 3600.0])
        #expect(resp.ok == true)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 1)

        // Simulate abrupt client crash / disconnect
        client.invalidate()

        // Wait briefly for asynchronous XPC invalidation callback on helper side
        var released = false
        for _ in 0..<40 {
            if !harness.controller.getHelperState().hasActiveHold {
                released = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(released == true)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
        #expect(try harness.clientSMC.readUInt(key: "Ftst", bypassInventory: true) == 0)
    }

    // MARK: - 6. 15-Second Heartbeat Watchdog

    @Test("15-second heartbeat watchdog releases fans when client stops sending heartbeats")
    func heartbeatWatchdogTimeout() throws {
        let clock = VirtualHandoffClock(initialSeconds: 0.0)
        let harness = try makeTestHarness(clock: clock)
        defer { harness.server.invalidate() }

        let connID = UUID()
        let resp = harness.controller.setFanTargets(connectionID: connID, pid: 1234, targets: [0: 3000.0])
        #expect(resp.ok == true)

        // At t = 10s, send heartbeat -> still active
        clock.advance(by: 10.0)
        #expect(harness.controller.heartbeat(connectionID: connID, pid: 1234).ok == true)
        harness.controller.watchdogTick()
        #expect(harness.controller.getHelperState().hasActiveHold == true)

        // At t = 24s (14s since heartbeat) -> still active
        clock.advance(by: 14.0)
        harness.controller.watchdogTick()
        #expect(harness.controller.getHelperState().hasActiveHold == true)

        // At t = 25.5s (15.5s since heartbeat) -> watchdog expires session & releases fans
        clock.advance(by: 1.5)
        harness.controller.watchdogTick()
        #expect(harness.controller.getHelperState().hasActiveHold == false)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
        #expect(try harness.clientSMC.readUInt(key: "Ftst", bypassInventory: true) == 0)
    }

    // MARK: - 7. Root ThermalFloor (0 Reads When Idle + 95 °C Emergency Override)

    @Test("Watchdog retry that completes a pending release clears the stale release error")
    func watchdogRetryClearsPendingReleaseError() throws {
        let harness = try makeTestHarness()
        let connID = UUID()
        #expect(harness.controller.setFanTargets(connectionID: connID, pid: 903, targets: [0: 2500.0]).ok == true)

        // Firmware keeps the fan in manual mode longer than the release verify window.
        let stuck = Mutex(true)
        harness.transport.setWriteInterceptor { key, bytes, entries in
            if key == "F0Md", bytes.first == 0, stuck.withLock({ $0 }) {
                return .storeCustom([1])
            }
            return .accept
        }

        let restore = harness.controller.restoreAutomatic(connectionID: connID, pid: 903)
        #expect(restore.ok == false)
        #expect(harness.controller.getHelperState().lastError?.contains("pending retry") == true)

        // Firmware hands the fan back; the next watchdog retry succeeds and must clear the error.
        stuck.withLock { $0 = false }
        harness.controller.watchdogTick()
        #expect(harness.handoff.isReleasePending == false)
        #expect(harness.controller.getHelperState().lastError == nil)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
    }

    @Test("Root ThermalFloor performs 0 SMC reads when idle, forces Max RPM at >=95 °C, and recovers at <90 °C")
    func rootThermalFloorBehavior() throws {
        let thermalSource = CountingThermalSource(initialCelsius: 60.0)
        let harness = try makeTestHarness(thermalSource: thermalSource)
        defer { harness.server.invalidate() }

        // 1. No active hold -> 0 reads across 10 ticks
        for _ in 0..<10 {
            let action = harness.controller.thermalFloorTick()
            #expect(action == .idleSkipped)
        }
        #expect(thermalSource.readCount == 0)

        // 2. Client sets dangerously low manual RPM (1400 RPM)
        let connID = UUID()
        let resp = harness.controller.setFanTargets(connectionID: connID, pid: 555, targets: [0: 1400.0])
        #expect(resp.ok == true)
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 1400.0)

        // 3. Nominal temperature (72 °C) -> stays at 1400 RPM
        thermalSource.setCelsius(72.0)
        #expect(harness.controller.thermalFloorTick() == .nominal(maxCelsius: 72.0))
        #expect(thermalSource.readCount == 1)
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 1400.0)

        // 4. Critical temperature (95.5 °C) -> immediate override to 4900 RPM Max
        thermalSource.setCelsius(95.5)
        #expect(harness.controller.thermalFloorTick() == .engageEmergencyMax(maxCelsius: 95.5))
        #expect(harness.controller.getHelperState().thermalFloorActive == true)
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 4900.0)

        // Even if frozen/misbehaving client tries to write 1200 RPM during override, fan stays at 4900 RPM
        let lowWrite = harness.controller.setFanTargets(connectionID: connID, pid: 555, targets: [0: 1200.0])
        #expect(lowWrite.ok == true)
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 4900.0)

        // 5. Hysteresis check: 92 °C remains in override
        thermalSource.setCelsius(92.0)
        #expect(harness.controller.thermalFloorTick() == .maintainEmergencyMax(maxCelsius: 92.0))
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 4900.0)

        // 6. Cools below 90 °C (88.5 °C) -> exits override and restores client's latest target (1200 RPM)
        thermalSource.setCelsius(88.5)
        #expect(harness.controller.thermalFloorTick() == .clearEmergency(maxCelsius: 88.5))
        #expect(harness.controller.getHelperState().thermalFloorActive == false)
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 1200.0)

        // 7. Trigger override again, then disconnect client during override -> must return to Auto once < 90 °C
        thermalSource.setCelsius(96.0)
        #expect(harness.controller.thermalFloorTick() == .engageEmergencyMax(maxCelsius: 96.0))
        harness.controller.handleConnectionInvalidated(connectionID: connID)
        // Still pinned to 4900 RPM while >= 90 °C
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 1)
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 4900.0)

        thermalSource.setCelsius(87.0)
        #expect(harness.controller.thermalFloorTick() == .clearEmergency(maxCelsius: 87.0))
        #expect(harness.controller.getHelperState().hasActiveHold == false)
        #expect(harness.controller.getHelperState().thermalFloorActive == false)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
        #expect(try harness.clientSMC.readUInt(key: "Ftst", bypassInventory: true) == 0)
    }

    // MARK: - 8. StartupFanReconcile After SIGKILL

    @Test("StartupFanReconcile detects and cleans orphaned manual fan locks after helper SIGKILL")
    func startupFanReconcileAfterSIGKILL() throws {
        let transport = makeM4Transport()
        // Simulate orphaned manual state left behind by a SIGKILL'd helper
        transport.set(key: "F0Md", type: .ui8, bytes: [1])
        transport.set(key: "Ftst", type: .ui8, bytes: [1])
        transport.setDouble(key: "F0Tg", type: .flt, value: 4200.0)

        let harness = try makeTestHarness(transport: transport)
        defer { harness.server.invalidate() }

        let outcome = harness.controller.reconcileOnStartup()
        #expect(outcome == .reconciledToAutomatic(orphanedFans: [0], ftstWasNonZero: true))
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
        #expect(try harness.clientSMC.readUInt(key: "Ftst", bypassInventory: true) == 0)

        // Second reconcile sees clean automatic state
        let second = harness.controller.reconcileOnStartup()
        #expect(second == .cleanAlreadyAutomatic)
    }

    // MARK: - 9. Sleep / Wake

    @Test("Sleep drops the old session; wake requires a fresh target after the console check")
    func sleepAndWakeReapplyCycle() throws {
        let transport = makeM4Transport()
        let invalidateCounter = Mutex(0)
        let scheduledWork = Mutex<[(delay: Double, block: @Sendable () -> Void)]>([])

        let harness = try makeTestHarness(
            transport: transport,
            config: HelperController.Config(wakeReapplyDelaysSeconds: [0.0, 1.0, 3.0]),
            onWakeInvalidate: {
                invalidateCounter.withLock { $0 += 1 }
            },
            wakeScheduler: { delay, block in
                scheduledWork.withLock { $0.append((delay, block)) }
            }
        )
        defer { harness.server.invalidate() }

        let connID = UUID()
        let setResp = harness.controller.setFanTargets(connectionID: connID, pid: 777, targets: [0: 3200.0])
        #expect(setResp.ok == true)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 1)

        // 1. WillSleep -> releases fans to Auto & blocks writes
        let sleepRelease = harness.controller.handleSystemWillSleep()
        #expect(sleepRelease == .released)
        #expect(harness.controller.getHelperState().isSleeping == true)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
        #expect(try harness.clientSMC.readUInt(key: "Ftst", bypassInventory: true) == 0)

        let writeDuringSleep = harness.controller.setFanTargets(connectionID: connID, pid: 777, targets: [0: 4000.0])
        #expect(writeDuringSleep.ok == false)
        #expect(writeDuringSleep.errorCode == .systemSleeping)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)

        // 2. DidWake -> invalidates caches and schedules [0, 1, 3]s reapply passes
        harness.controller.handleSystemDidWake()
        #expect(harness.controller.getHelperState().isSleeping == false)
        #expect(invalidateCounter.withLock { $0 } == 1)

        #expect(!harness.controller.getHelperState().hasActiveHold)
        #expect(!harness.controller.heartbeat(connectionID: connID, pid: 777).ok)
        #expect(scheduledWork.withLock { $0.isEmpty })
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
        let fresh = harness.controller.setFanTargets(connectionID: connID, pid: 777, targets: [0: 2400])
        #expect(fresh.ok)
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 2400)
    }

    @Test("Only the independent emergency override can resume on wake without a client")
    func emergencyAfterWake() throws {
        let thermal = CountingThermalSource(initialCelsius: 97)
        let scheduled = Mutex<[@Sendable () -> Void]>([])
        let harness = try makeTestHarness(thermalSource: thermal, wakeScheduler: { _, work in
            scheduled.withLock { $0.append(work) }
        })
        defer { harness.server.invalidate() }
        #expect(harness.controller.setFanTargets(connectionID: UUID(), pid: 777, targets: [0: 2300]).ok)
        _ = harness.controller.thermalFloorTick()
        #expect(harness.controller.handleSystemWillSleep() == .released)
        harness.controller.handleSystemDidWake()
        let tasks = scheduled.withLock { $0 }
        try #require(tasks.count == 3)
        tasks[0]()
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 4900)
        thermal.setCelsius(80)
        _ = harness.controller.thermalFloorTick()
        tasks[1]()
        tasks[2]()
        #expect(!harness.controller.getHelperState().hasActiveHold)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
    }

    // MARK: - 10. Clean SIGTERM Shutdown

    @Test("Helper terminate() releases fans cleanly and rejects subsequent commands")
    func cleanTerminationReleasesFans() throws {
        let harness = try makeTestHarness()
        defer { harness.server.invalidate() }

        let connID = UUID()
        #expect(harness.controller.setFanTargets(connectionID: connID, pid: 888, targets: [0: 3800.0]).ok == true)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 1)

        let releaseResult = harness.controller.terminate()
        #expect(releaseResult == .released)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
        #expect(try harness.clientSMC.readUInt(key: "Ftst", bypassInventory: true) == 0)

        let postTerm = harness.controller.setFanTargets(connectionID: connID, pid: 888, targets: [0: 3800.0])
        #expect(postTerm.ok == false)
        #expect(postTerm.errorCode == .helperTerminating)
    }

    // MARK: - 11. SMAppService Launchd Plist Spec

    @Test("Launchd plist template specifies RunAtLoad=false and ProcessType=Adaptive")
    func launchdPlistSpec() {
        let plist = HelperDaemonService.launchdPlistDictionary()
        #expect(plist["RunAtLoad"] as? Bool == false)
        #expect(plist["ProcessType"] as? String == "Adaptive")
        #expect(plist["Label"] as? String == HelperXPCConstants.machServiceName)
        let machServices = plist["MachServices"] as? [String: Bool]
        #expect(machServices?[HelperXPCConstants.machServiceName] == true)
    }

    @Test("RootThermalFloor releases fans to macOS Auto after 3 consecutive nil reads instead of latching at 100%")
    func rootThermalFloorSensorFaultReleasesToAuto() throws {
        let thermalSource = CountingThermalSource(initialCelsius: 96.5)
        let harness = try makeTestHarness(thermalSource: thermalSource)
        defer { harness.server.invalidate() }

        let connID = UUID()
        #expect(harness.controller.setFanTargets(connectionID: connID, pid: 501, targets: [0: 2400.0]).ok == true)

        // Trigger emergency 100% Max RPM
        #expect(harness.controller.thermalFloorTick() == .engageEmergencyMax(maxCelsius: 96.5))
        #expect(harness.controller.getHelperState().thermalFloorActive == true)
        #expect(try harness.clientSMC.readDouble(key: "F0Tg", bypassInventory: true) == 4900.0)

        // Sensor begins returning nil
        thermalSource.setCelsius(nil)
        #expect(harness.controller.thermalFloorTick() == .maintainEmergencyMax(maxCelsius: nil))
        #expect(harness.controller.thermalFloorTick() == .maintainEmergencyMax(maxCelsius: nil))

        // 3rd consecutive missing tick -> clears override and hands fans back to macOS Auto
        #expect(harness.controller.thermalFloorTick() == .sensorFaultFallbackToAuto(consecutiveMisses: 3))
        let state = harness.controller.getHelperState()
        #expect(state.thermalFloorActive == false)
        #expect(state.hasActiveHold == false)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 0)
        #expect(try harness.clientSMC.readUInt(key: "Ftst", bypassInventory: true) == 0)
    }

    @Test("Slow M4 takeover (>15s) is not aborted by watchdog and refreshes heartbeat on completion")
    func slowTakeoverSurvivesWatchdogAndRefreshesHeartbeat() throws {
        // Custom clock that invokes watchdogTick() once elapsed time crosses 16s during acquire()
        final class WatchdogTriggerClock: HandoffClock, Sendable {
            private struct State: Sendable {
                var now: Double = 0.0
                var firedWatchdog: Bool = false
            }
            private let state = Mutex(State())
            private let onCrossThreshold = Mutex<(@Sendable () -> Void)?>(nil)

            var nowSeconds: Double { state.withLock { $0.now } }

            func setThresholdHandler(_ handler: @escaping @Sendable () -> Void) {
                onCrossThreshold.withLock { $0 = handler }
            }

            func sleep(seconds: Double) {
                guard seconds > 0 else { return }
                let shouldFire: Bool = state.withLock { s in
                    s.now += seconds
                    if !s.firedWatchdog && s.now >= 16.0 {
                        s.firedWatchdog = true
                        return true
                    }
                    return false
                }
                if shouldFire {
                    onCrossThreshold.withLock { $0 }?()
                }
            }
        }

        let transport = makeM4Transport()
        // Reject F0Md=1 writes for the first 165 polls (~17s with 0.5s Ftst settle + 0.1s poll)
        let writeAttempts = Mutex(0)
        transport.setWriteInterceptor { key, _, _ in
            if key == "F0Md" {
                let count = writeAttempts.withLock { c -> Int in
                    c += 1
                    return c
                }
                if count <= 165 {
                    return .reject(.smcError(key: key, code: 0x85))
                }
            }
            return .accept
        }

        let clock = WatchdogTriggerClock()
        let harness = try makeTestHarness(transport: transport, clock: clock)
        defer { harness.server.invalidate() }

        let controller = harness.controller
        clock.setThresholdHandler {
            controller.watchdogTick()
        }

        let connID = UUID()
        let resp = controller.setFanTargets(connectionID: connID, pid: 901, targets: [0: 3100.0])
        #expect(resp.ok == true)
        #expect(resp.appliedTargets[0] == 3100.0)
        #expect(clock.nowSeconds >= 16.0)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 1)

        // Immediate watchdog tick right after slow takeover must NOT expire the freshly-completed session
        controller.watchdogTick()
        #expect(controller.getHelperState().hasActiveHold == true)
        #expect(try harness.clientSMC.readUInt(key: "F0Md", bypassInventory: true) == 1)
    }

    @Test("thermalFloorTick reads temperature outside HelperController state lock (no re-entrancy deadlock)")
    func thermalFloorReadDoesNotHoldStateLock() throws {
        final class ReentrantThermalSource: ThermalFloorTemperatureSource, Sendable {
            private let onRead = Mutex<(@Sendable () -> Void)?>(nil)
            func setOnRead(_ handler: @escaping @Sendable () -> Void) {
                onRead.withLock { $0 = handler }
            }
            func readCriticalMaxCelsius() -> Double? {
                onRead.withLock { $0 }?()
                return 68.0
            }
        }

        let source = ReentrantThermalSource()
        let transport = makeM4Transport()
        let smc = SMCClient(transport: transport)
        let handoff = FanHandoff(client: smc, clock: VirtualHandoffClock())
        let controller = HelperController(
            smcClient: smc,
            handoff: handoff,
            thermalSource: source
        )

        let connID = UUID()
        #expect(controller.setFanTargets(connectionID: connID, pid: 902, targets: [0: 2500.0]).ok == true)

        let observedHoldInsideRead = Mutex(false)
        source.setOnRead {
            // If state lock were held during readCriticalMaxCelsius(), this would deadlock immediately.
            let snap = controller.getHelperState()
            observedHoldInsideRead.withLock { $0 = snap.hasActiveHold }
        }

        let action = controller.thermalFloorTick()
        #expect(action == .nominal(maxCelsius: 68.0))
        #expect(observedHoldInsideRead.withLock { $0 } == true)
    }

    // MARK: - Fan safety regressions (docs/SAFETY-FIXES.tr.md)

    @Test("Emergency max retries after a failed write while the die is still hot")
    func auditEmergencyRetry() throws {
        let source = CountingThermalSource(initialCelsius: 96)
        let h = try makeTestHarness(thermalSource: source)
        defer { h.server.invalidate() }
        let id = UUID()
        #expect(h.controller.setFanTargets(connectionID: id, pid: 101, targets: [0: 1400]).ok)
        h.transport.setWriteInterceptor { key, _, _ in
            key == "F0Tg" ? .reject(.notWritable(key)) : .accept
        }
        h.controller.thermalFloorTick()
        #expect(h.controller.getHelperState().lastError != nil)
        #expect(!h.controller.getHelperState().thermalFloorActive)
        #expect(!h.controller.setFanTargets(connectionID: id, pid: 101, targets: [0: 1200]).ok)
        h.transport.setWriteInterceptor(nil)
        source.setCelsius(92)
        h.controller.thermalFloorTick()
        #expect(h.controller.getHelperState().thermalFloorActive)
        #expect(try h.clientSMC.readDouble(key: "F0Tg") == 4900)
        #expect(try h.clientSMC.readUInt(key: "F0Md") == 1)
        #expect(h.controller.getHelperState().lastError == nil)
        h.transport.clearWriteLog()
        h.controller.thermalFloorTick()
        #expect(h.transport.writeLog.isEmpty)
    }

    @Test("A stuck Ftst flag must keep the release pending")
    func auditFtst() throws {
        let h = try makeTestHarness()
        defer { h.server.invalidate() }
        try h.handoff.acquire(targets: [0: 1800])
        h.transport.setWriteInterceptor { key, _, _ in
            key == "Ftst" ? .storeCustom([1]) : .accept
        }
        #expect(h.handoff.release() == .pendingRetry(stuckFans: [0]))
        #expect(try h.clientSMC.readUInt(key: "Ftst") == 1)
        #expect(h.controller.setFanTargets(connectionID: UUID(), pid: 101, targets: [0: 1500]).errorCode == .releasePending)
        h.transport.setWriteInterceptor(nil)
        h.controller.watchdogTick()
        #expect(try h.clientSMC.readUInt(key: "Ftst") == 0)
    }

    @Test("Losing capabilities during release must preserve the retry", arguments: [UInt8(0), 1, 255])
    func auditCapabilities(remainingFans: UInt8) throws {
        let h = try makeTestHarness(transport: makeM4Transport(fanCount: 2))
        defer { h.server.invalidate() }
        try h.handoff.acquire(targets: [0: 1800, 1: 2000])
        h.handoff.invalidateCapabilities()
        h.transport.set(key: "FNum", type: .ui8, bytes: [remainingFans])
        #expect(h.handoff.release() == .pendingRetry(stuckFans: [0, 1]))
        h.transport.set(key: "FNum", type: .ui8, bytes: [2])
        h.controller.watchdogTick()
        #expect(try h.clientSMC.readUInt(key: "F0Md") == 0)
        #expect(try h.clientSMC.readUInt(key: "F1Md") == 0)
    }

    @Test("A transient failure during startup must not leave an orphaned manual fan", arguments: ["FNum", "F0Md", "Ftst"])
    func auditStartup(key: String) throws {
        let h = try makeTestHarness()
        defer { h.server.invalidate() }
        h.transport.set(key: "F0Md", type: .ui8, bytes: [1])
        h.transport.set(key: key, type: .ui8, bytes: [])
        h.controller.reconcileOnStartup()
        #expect(h.controller.getHelperState().releasePending)
        h.transport.set(key: key, type: .ui8, bytes: [1])
        h.controller.watchdogTick()
        #expect(try h.clientSMC.readUInt(key: "F0Md") == 0)
        #expect(!h.controller.getHelperState().releasePending)
        #expect(h.controller.getHelperState().lastError == nil)
    }

    @Test("The helper rejects invalid RPM limits and recovers when they become readable")
    func auditHelperBounds() throws {
        let h = try makeTestHarness()
        defer { h.server.invalidate() }
        h.transport.setDouble(key: "F0Mx", type: .flt, value: 0)
        let id = UUID()
        #expect(!h.controller.setFanTargets(connectionID: id, pid: 101, targets: [0: 2300]).ok)
        #expect(h.transport.writeLog.isEmpty)
        h.transport.setDouble(key: "F0Mx", type: .flt, value: 4900)
        #expect(h.controller.setFanTargets(connectionID: id, pid: 101, targets: [0: 2300]).ok)
    }
}
