import Foundation
import HardwareSMC
import HardwareSensors
import LoadSampler
import Synchronization
import Testing
@testable import ThermalControlCore

@Suite("ThermalControlCore Tests")
struct ThermalControlCoreTests {

    // MARK: - Helpers

    private func makeReading(
        id: String = "Tp09",
        category: SensorCategory = .cpuP,
        celsius: Double
    ) -> TemperatureReading {
        TemperatureReading(id: id, name: id, category: category, source: .smc, celsius: celsius)
    }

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

    // MARK: - P2-1: Hybrid Control Pipeline

    @Test("TemperatureSmoother responds fast on rise (1.5s tau) and slowly on fall (20s tau)")
    func asymmetricEMASmoother() {
        var smoother = TemperatureSmoother(riseTimeConstant: 1.5, fallTimeConstant: 20.0)

        let t0 = smoother.update(rawCelsius: 40.0, dt: 1.0)
        #expect(t0 == 40.0)

        // Jump up to 80 °C for 1.5s -> should reach ~63.2% of step (40 + 40*(1 - e^-1) ≈ 65.28 °C)
        let risen = smoother.update(rawCelsius: 80.0, dt: 1.5)
        let expectedRise = 40.0 + 40.0 * (1.0 - exp(-1.0))
        #expect(abs(risen - expectedRise) < 0.01)

        // Drop back to 40 °C for 1.5s -> with 20s fall tau, should decay only ~7.2% of gap
        let fallen = smoother.update(rawCelsius: 40.0, dt: 1.5)
        let expectedFall = risen + (40.0 - risen) * (1.0 - exp(-1.5 / 20.0))
        #expect(abs(fallen - expectedFall) < 0.01)
        #expect(risen - fallen < 3.0)
    }

    @Test("FanCurve supports Linear and PCHIP interpolation with strict monotonicity (zero overshoot)")
    func fanCurveLinearAndPCHIP() {
        let points = [
            CurvePoint(celsius: 45, speedFraction: 0.0),
            CurvePoint(celsius: 55, speedFraction: 0.0),
            CurvePoint(celsius: 65, speedFraction: 0.8),
            CurvePoint(celsius: 85, speedFraction: 0.8),
            CurvePoint(celsius: 90, speedFraction: 1.0),
        ]

        let linear = FanCurve(points: points, interpolation: .linear)
        #expect(linear.evaluate(celsius: 30) == 0.0)
        #expect(abs(linear.evaluate(celsius: 60) - 0.4) < 1e-6)
        #expect(linear.evaluate(celsius: 100) == 1.0)

        let pchip = FanCurve(points: points, interpolation: .pchip)
        // Must pass through all control points exactly
        for pt in points {
            #expect(abs(pchip.evaluate(celsius: pt.celsius) - pt.speedFraction) < 1e-6)
        }

        // Verify strict monotonicity across 0.5 °C steps (flat plateaus must NOT overshoot!)
        var previous = -1.0
        var temp = 40.0
        while temp <= 95.0 {
            let val = pchip.evaluate(celsius: temp)
            #expect(val >= previous - 1e-9, "PCHIP must stay monotone at \(temp)°C")
            #expect(val >= 0.0 && val <= 1.0)
            if temp >= 65.0 && temp <= 85.0 {
                #expect(abs(val - 0.8) < 1e-6, "PCHIP must not overshoot flat plateau at \(temp)°C")
            }
            previous = val
            temp += 0.5
        }
    }

    @Test("LoadFeedforward ignores 3s spikes and engages at 4s sustained load")
    func loadFeedforwardSustain() {
        var ff = LoadFeedforward(config: LoadFeedforward.Config(
            enabled: true,
            cpuThresholdPercent: 60.0,
            gpuThresholdPercent: 60.0,
            releaseHysteresisPercent: 10.0,
            sustainSeconds: 4.0,
            minFloorFraction: 0.35,
            maxFloorFraction: 0.55
        ))

        // 3 seconds of 90% CPU burst -> still 0.0
        for _ in 0..<3 {
            let floor = ff.update(load: SystemLoadSnapshot(cpuPercent: 90.0, gpuPercent: 5.0), dt: 1.0)
            #expect(floor == 0.0)
            #expect(!ff.isEngaged)
        }

        // Drops back to 20% -> timer resets
        #expect(ff.update(load: SystemLoadSnapshot(cpuPercent: 20.0, gpuPercent: 5.0), dt: 1.0) == 0.0)
        #expect(ff.sustainedSeconds == 0.0)

        // Sustained 4s at 80% CPU (halfway between 60% and 100% -> 0.45 floor)
        for _ in 0..<3 {
            #expect(ff.update(load: SystemLoadSnapshot(cpuPercent: 80.0, gpuPercent: 0.0), dt: 1.0) == 0.0)
        }
        let engagedFloor = ff.update(load: SystemLoadSnapshot(cpuPercent: 80.0, gpuPercent: 0.0), dt: 1.0)
        #expect(ff.isEngaged)
        #expect(abs(engagedFloor - 0.45) < 1e-6)

        // Inside hysteresis band (55% >= 50%) -> holds minFloorFraction (0.35)
        let hysteresisFloor = ff.update(load: SystemLoadSnapshot(cpuPercent: 55.0, gpuPercent: 0.0), dt: 1.0)
        #expect(ff.isEngaged)
        #expect(abs(hysteresisFloor - 0.35) < 1e-6)

        // Below hysteresis (45% < 50%) -> disengages
        #expect(ff.update(load: SystemLoadSnapshot(cpuPercent: 45.0, gpuPercent: 0.0), dt: 1.0) == 0.0)
        #expect(!ff.isEngaged)
    }

    @Test("ThermalRateEstimator adds boost on rapid temperature rise (>= 2.5 °C/s) and zero on cooling")
    func rateBoostCalculation() {
        var estimator = ThermalRateEstimator(config: ThermalRateEstimator.Config(
            thresholdCelsiusPerSec: 2.5,
            fullBoostRateCelsiusPerSec: 6.0,
            maxBoostFraction: 0.25,
            rateSmoothingTau: 0.0
        ))

        // Baseline
        #expect(estimator.update(rawCelsius: 50.0, dt: 1.0) == 0.0)
        // Slow rise (+1.0 °C/s) -> no boost
        #expect(estimator.update(rawCelsius: 51.0, dt: 1.0) == 0.0)
        // Rapid rise (+6.0 °C/s) -> full boost 0.25
        let fullBoost = estimator.update(rawCelsius: 57.0, dt: 1.0)
        #expect(abs(fullBoost - 0.25) < 1e-6)
        // Cooling (-4.0 °C/s) -> 0.0
        #expect(estimator.update(rawCelsius: 53.0, dt: 1.0) == 0.0)

        // Cool single-core spike below minActiveCelsius (60 °C) must NOT trigger boost
        var gated = ThermalRateEstimator(config: ThermalRateEstimator.Config(
            thresholdCelsiusPerSec: 2.5,
            fullBoostRateCelsiusPerSec: 6.0,
            maxBoostFraction: 0.25,
            rateSmoothingTau: 0.0,
            minActiveCelsius: 60.0
        ))
        #expect(gated.update(rawCelsius: 48.0, dt: 1.0) == 0.0)
        #expect(gated.update(rawCelsius: 55.0, dt: 1.0) == 0.0) // +7 °C/s, still < 60 °C -> suppressed
        #expect(gated.update(rawCelsius: 62.0, dt: 1.0) > 0.20) // +7 °C/s and >= 60 °C -> engages
    }

    // MARK: - P2-2: SafetyPolicy & FanTargetStabilizer

    @Test("SafetyPolicy triggers emergency Max at 95°C, holds at 91°C, clears below 90°C, and falls back after 3 sensor misses")
    func safetyPolicyHysteresisAndSensorLoss() {
        var policy = SafetyPolicy()

        #expect(policy.evaluate(aggregates: ThermalAggregates(cpu: 85.0)) == .normal)
        #expect(policy.evaluate(aggregates: ThermalAggregates(cpu: 95.0)) == .emergencyMax(reasons: [.dieCritical]))
        // Hysteresis: still latched at 91 °C
        #expect(policy.evaluate(aggregates: ThermalAggregates(cpu: 91.0)) == .emergencyMax(reasons: [.dieCritical]))
        // Clears below 90 °C
        #expect(policy.evaluate(aggregates: ThermalAggregates(cpu: 89.5)) == .normal)

        // Battery critical >= 55 °C
        #expect(policy.evaluate(aggregates: ThermalAggregates(cpu: 50.0, battery: 56.0)) == .emergencyMax(reasons: [.batteryCritical]))
        #expect(policy.evaluate(aggregates: ThermalAggregates(cpu: 50.0, battery: 49.0)) == .normal)

        // 3 consecutive missing primary die ticks -> sensorFaultFallbackToAuto
        #expect(policy.evaluate(aggregates: ThermalAggregates()) == .normal)
        #expect(policy.evaluate(aggregates: ThermalAggregates()) == .normal)
        #expect(policy.evaluate(aggregates: ThermalAggregates()) == .sensorFaultFallbackToAuto(consecutiveMisses: 3))
    }

    @Test("FanTargetStabilizer ramps up immediately (0s dwell), holds 15s cooldown on fall, and bypasses on emergency")
    func stabilizerAsymmetricDwellAndSlew() {
        var stabilizer = FanTargetStabilizer(config: FanTargetStabilizer.Config(
            riseDwellSeconds: 0.0,
            fallCooldownSeconds: 15.0,
            riseSlewRateRPMPerSec: 700.0,
            fallSlewRateRPMPerSec: 150.0,
            deadbandRPM: 150.0
        ))

        // Initial target = 1000 RPM
        let initOut = stabilizer.update(desiredRPM: 1000, minRPM: 1000, maxRPM: 4900, dt: 1.0)
        #expect(initOut.targetRPM == 1000)

        // Deadband ignores +100 RPM jitter
        let deadbandOut = stabilizer.update(desiredRPM: 1100, minRPM: 1000, maxRPM: 4900, dt: 1.0)
        #expect(deadbandOut.targetRPM == 1000)
        #expect(!deadbandOut.didChange)

        // Immediate rise (0s dwell), limited by 700 RPM/s slew rate over 2s -> +1400 RPM = 2400 RPM
        let riseOut = stabilizer.update(desiredRPM: 3500, minRPM: 1000, maxRPM: 4900, dt: 2.0)
        #expect(abs(riseOut.targetRPM - 2400) < 1e-6)
        #expect(riseOut.didChange)

        // Request fall to 1000 RPM -> held during 15s cooldown
        for _ in 0..<14 {
            let hold = stabilizer.update(desiredRPM: 1000, minRPM: 1000, maxRPM: 4900, dt: 1.0)
            #expect(abs(hold.targetRPM - 2400) < 1e-6)
            #expect(hold.inFallCooldown)
        }
        // At 15s cooldown complete -> falls by 150 RPM/s * 1s = 2250 RPM
        let fallStep = stabilizer.update(desiredRPM: 1000, minRPM: 1000, maxRPM: 4900, dt: 1.0)
        #expect(abs(fallStep.targetRPM - 2250) < 1e-6)
        #expect(!fallStep.inFallCooldown)

        // Emergency bypass jumps straight to 4900 RPM immediately
        let emergencyOut = stabilizer.update(desiredRPM: 4900, minRPM: 1000, maxRPM: 4900, dt: 1.0, emergencyBypass: true)
        #expect(emergencyOut.targetRPM == 4900)
        #expect(emergencyOut.didChange)
    }

    // MARK: - P2-3: FanHandoff State Machine

    @Test("FanHandoff M4 slow takeover succeeds within 20s shared budget after Ftst=1 and 500ms settle")
    func fanHandoffM4SlowTakeover() throws {
        let transport = makeM4Transport(fanCount: 1, minRPM: 1000, maxRPM: 4900, includeFtst: true)
        let clock = VirtualHandoffClock()

        // Simulate M4 thermalmonitord ignoring F0Md=1 for the first 3.0 virtual seconds after Ftst=1
        let ftstSetTime = Mutex<Double?>(nil)
        transport.setWriteInterceptor { key, bytes, _ in
            if key == "Ftst", bytes.first == 1 {
                ftstSetTime.withLock { $0 = clock.nowSeconds }
                return .accept
            }
            if key == "F0Md", bytes.first == 1 {
                let elapsed = ftstSetTime.withLock { t in t.map { clock.nowSeconds - $0 } ?? 0.0 }
                if elapsed < 3.0 {
                    // thermalmonitord resets F0Md back to 0 until it releases the stopped fan
                    return .storeCustom([0])
                }
                return .accept
            }
            return .accept
        }

        let client = SMCClient(transport: transport)
        let handoff = FanHandoff(client: client, clock: clock)

        // Request 6000 RPM (above max 4900) -> must clamp to 4900 RPM
        let applied = try handoff.acquire(targets: [0: 6000.0])
        #expect(applied[0] == 4900.0)
        #expect(try client.readUInt(key: "Ftst", bypassInventory: true) == 1)
        #expect(try client.readUInt(key: "F0Md", bypassInventory: true) == 1)
        #expect(abs((try client.readDouble(key: "F0Tg", bypassInventory: true)) - 4900.0) < 0.1)
        #expect(clock.nowSeconds >= 3.0 && clock.nowSeconds < 20.5)
    }

    @Test("FanHandoff M4 rolls back cleanly when 20s takeover budget is exceeded")
    func fanHandoffM4TimeoutRollback() {
        let transport = makeM4Transport(fanCount: 1, includeFtst: true)
        let clock = VirtualHandoffClock()

        // F0Md never accepts 1
        transport.setWriteInterceptor { key, bytes, _ in
            if key == "F0Md", bytes.first == 1 {
                return .storeCustom([0])
            }
            return .accept
        }

        let client = SMCClient(transport: transport)
        let handoff = FanHandoff(client: client, clock: clock)

        #expect(throws: FanHandoffError.self) {
            try handoff.acquire(targets: [0: 3000.0])
        }

        // Rollback must have reset Ftst = 0
        #expect((try? client.readUInt(key: "Ftst", bypassInventory: true)) == 0)
        #expect(clock.nowSeconds >= 20.5)
    }

    @Test("FanHandoff M4 release accepts mode 3 (system) after Ftst=0 even if F0Md=0 failed, and never writes F0Tg=0")
    func fanHandoffM4ReleaseMode3Verification() throws {
        let transport = makeM4Transport(fanCount: 1, includeFtst: true)
        let clock = VirtualHandoffClock()
        let client = SMCClient(transport: transport)
        let handoff = FanHandoff(client: client, clock: clock)

        // Acquire normally first
        _ = try handoff.acquire(targets: [0: 3200.0])
        transport.clearWriteLog()

        // Now simulate M4 firmware behavior on release:
        // - Writing F0Md=0 while Ftst=1 returns SMC error
        // - Writing Ftst=0 causes firmware to transition F0Md to mode 3 (system)
        transport.setWriteInterceptor { key, bytes, entries in
            if key == "F0Md", bytes.first == 0 {
                return .reject(.smcError(key: "F0Md", code: 0x86))
            }
            if key == "Ftst", bytes.first == 0 {
                if let f0mdKey = SMCKey("F0Md"), var entry = entries[f0mdKey.rawValue] {
                    entry.bytes = [3]
                    entries[f0mdKey.rawValue] = entry
                }
                return .accept
            }
            return .accept
        }

        let result = handoff.release()
        #expect(result == .released)
        #expect(!handoff.isReleasePending)
        #expect(try client.readUInt(key: "F0Md", bypassInventory: true) == 3)
        #expect(try client.readUInt(key: "Ftst", bypassInventory: true) == 0)

        // Critical safety invariant: release must NEVER write F0Tg = 0 on Apple Silicon
        let tgWrites = transport.writeLog.filter { $0.key == "F0Tg" }
        #expect(tgWrites.isEmpty)
    }

    @Test("FanHandoff sets releasePending when stuck and retries cleanly on next watchdog tick")
    func fanHandoffReleasePendingRetry() throws {
        let transport = makeM4Transport(fanCount: 1, includeFtst: true)
        let clock = VirtualHandoffClock()
        let client = SMCClient(transport: transport)
        let handoff = FanHandoff(client: client, clock: clock)

        _ = try handoff.acquire(targets: [0: 2800.0])

        // Firmware temporarily stuck in mode 1
        let stuck = Mutex(true)
        transport.setWriteInterceptor { key, bytes, entries in
            if key == "F0Md", bytes.first == 0, stuck.withLock({ $0 }) {
                return .storeCustom([1])
            }
            if key == "Ftst", bytes.first == 0, !stuck.withLock({ $0 }) {
                if let f0mdKey = SMCKey("F0Md"), var entry = entries[f0mdKey.rawValue] {
                    entry.bytes = [0]
                    entries[f0mdKey.rawValue] = entry
                }
            }
            return .accept
        }

        let firstRelease = handoff.release()
        #expect(firstRelease == .pendingRetry(stuckFans: [0]))
        #expect(handoff.isReleasePending)

        // Firmware recovers -> retry succeeds
        stuck.withLock { $0 = false }
        let retry = handoff.retryPendingReleaseIfNeeded()
        #expect(retry == .released)
        #expect(!handoff.isReleasePending)
    }

    @Test("FanHandoff M4 release waits for the lagging firmware mode flip instead of reporting a stuck fan")
    func fanHandoffM4ReleaseWaitsForFirmwareLag() throws {
        /// Virtual clock that lets the test change SMC state as virtual time passes.
        final class SteppingClock: HandoffClock, Sendable {
            let base = VirtualHandoffClock()
            private let onSleep = Mutex<(@Sendable (Double) -> Void)?>(nil)
            func setOnSleep(_ handler: @escaping @Sendable (Double) -> Void) {
                onSleep.withLock { $0 = handler }
            }
            var nowSeconds: Double { base.nowSeconds }
            func sleep(seconds: Double) {
                base.sleep(seconds: seconds)
                onSleep.withLock { $0 }?(base.nowSeconds)
            }
        }

        let transport = makeM4Transport(fanCount: 1, includeFtst: true)
        let clock = SteppingClock()
        let client = SMCClient(transport: transport)
        let handoff = FanHandoff(client: client, clock: clock)
        _ = try handoff.acquire(targets: [0: 3000.0])

        // Real M4 behavior: F0Md=0 is rejected while Ftst=1, and after Ftst=0 the firmware
        // keeps reporting mode 1 for a few hundred ms before handing the fan back (mode 3).
        transport.setWriteInterceptor { key, bytes, _ in
            if key == "F0Md", bytes.first == 0 {
                return .reject(.smcError(key: "F0Md", code: 0x86))
            }
            return .accept
        }
        let releaseStart = clock.nowSeconds
        clock.setOnSleep { now in
            if now - releaseStart >= 0.3 {
                transport.set(key: "F0Md", type: .ui8, bytes: [3])
            }
        }

        let result = handoff.release()
        #expect(result == .released)
        #expect(!handoff.isReleasePending)
        let waited = clock.nowSeconds - releaseStart
        #expect(waited >= 0.3 && waited < 1.0)
    }

    @Test("FanHandoff rolls back all fans if a partial F%dTg write fails on a multi-fan Mac")
    func fanHandoffPartialTargetWriteRollback() {
        let transport = makeM4Transport(fanCount: 2, minRPM: 1200, maxRPM: 5500, includeFtst: true)
        transport.setWriteInterceptor { key, _, _ in
            if key == "F1Tg" {
                return .reject(.smcError(key: "F1Tg", code: 0x86))
            }
            return .accept
        }

        let client = SMCClient(transport: transport)
        let handoff = FanHandoff(client: client, clock: VirtualHandoffClock())

        #expect(throws: FanHandoffError.self) {
            try handoff.acquire(targets: [0: 3500.0, 1: 3500.0])
        }

        // Rollback must restore both fans and Ftst to automatic
        #expect((try? client.readUInt(key: "F0Md", bypassInventory: true)) == 0)
        #expect((try? client.readUInt(key: "F1Md", bypassInventory: true)) == 0)
        #expect((try? client.readUInt(key: "Ftst", bypassInventory: true)) == 0)
        #expect(handoff.activeManualFans.isEmpty)
    }

    @Test("FanHandoff supports M5 lowercase F%dmd and Intel FS! bitmask protocols")
    func fanHandoffM5AndIntelProtocols() throws {
        // M5: F0md (no Ftst)
        let m5Transport = InMemorySMCTransport(allowWrites: true)
        m5Transport.set(key: "FNum", type: .ui8, bytes: [1])
        m5Transport.setDouble(key: "F0Mn", type: .flt, value: 1200)
        m5Transport.setDouble(key: "F0Mx", type: .flt, value: 5200)
        m5Transport.setDouble(key: "F0Tg", type: .flt, value: 1200)
        m5Transport.set(key: "F0md", type: .ui8, bytes: [0])

        let m5Client = SMCClient(transport: m5Transport)
        let m5Handoff = FanHandoff(client: m5Client, clock: VirtualHandoffClock())
        let m5Caps = try m5Handoff.detectCapabilities()
        #expect(m5Caps.controlProtocol == .appleSiliconM5)
        #expect(!m5Caps.hasFtst)

        _ = try m5Handoff.acquire(targets: [0: 3600])
        #expect(try m5Client.readUInt(key: "F0md", bypassInventory: true) == 1)
        #expect(m5Handoff.release() == .released)
        #expect(try m5Client.readUInt(key: "F0md", bypassInventory: true) == 0)

        // Intel: FS! 16-bit bitmask, 2 fans
        let intelTransport = InMemorySMCTransport(allowWrites: true)
        intelTransport.set(key: "FNum", type: .ui8, bytes: [2])
        intelTransport.set(key: "FS! ", type: .ui16, bytes: [0x00, 0x00])
        for i in 0..<2 {
            intelTransport.setDouble(key: "F\(i)Mn", type: .fpe2, value: 1800)
            intelTransport.setDouble(key: "F\(i)Mx", type: .fpe2, value: 6000)
            intelTransport.setDouble(key: "F\(i)Tg", type: .fpe2, value: 1800)
        }

        let intelClient = SMCClient(transport: intelTransport)
        let intelHandoff = FanHandoff(client: intelClient, clock: VirtualHandoffClock())
        let intelCaps = try intelHandoff.detectCapabilities()
        #expect(intelCaps.controlProtocol == .intelBitmask)

        _ = try intelHandoff.acquire(targets: [0: 4000, 1: 4200])
        #expect(try intelClient.readUInt(key: "FS! ", bypassInventory: true) == 0b11)
        #expect(intelHandoff.release() == .released)
        #expect(try intelClient.readUInt(key: "FS! ", bypassInventory: true) == 0)
    }

    // MARK: - P2-4: End-to-End 4.5-Minute Build Simulation

    @Test("End-to-end 4.5-minute M4 build simulation with Aggressive / Build profile, cooldown, emergency, and sensor dropout")
    func endToEndBuildSimulation() throws {
        let transport = makeM4Transport(fanCount: 1, minRPM: 1000, maxRPM: 4900, includeFtst: true)
        let client = SMCClient(transport: transport)
        let handoff = FanHandoff(client: client, clock: VirtualHandoffClock())
        let caps = try handoff.detectCapabilities()

        var engine = ThermalControlEngine(profile: .aggressiveBuild)
        let dt = 1.0

        func step(cpuTemp: Double?, cpuLoad: Double, gpuLoad: Double = 5.0) throws -> ControlEvaluation {
            let readings = cpuTemp.map { [makeReading(id: "Tp09", category: .cpuP, celsius: $0)] } ?? []
            let eval = engine.evaluate(ControlTickInput(
                readings: readings,
                load: SystemLoadSnapshot(cpuPercent: cpuLoad, gpuPercent: gpuLoad),
                fans: caps.fans,
                dt: dt
            ))
            switch eval.action {
            case .applyTargets(let targets, let shouldWrite, _):
                if shouldWrite {
                    _ = try handoff.acquire(targets: targets)
                }
            case .releaseToAutomatic:
                _ = handoff.release()
            }
            return eval
        }

        // Phase A: Idle (42 °C, 10% CPU) -> fan stays at minRPM (1000)
        let idleEval = try step(cpuTemp: 42.0, cpuLoad: 10.0)
        #expect(idleEval.combinedFraction == 0.0)
        #expect(handoff.lastAppliedTargets[0] == 1000.0)

        // Phase B: Brief 3s browser spike (85% CPU, 50 °C) -> LoadFeedforward must NOT engage
        for _ in 0..<3 {
            let spike = try step(cpuTemp: 50.0, cpuLoad: 85.0)
            #expect(spike.loadFloorFraction == 0.0)
        }
        // Return to idle for 1s to reset sustain timer
        _ = try step(cpuTemp: 46.0, cpuLoad: 12.0)

        // Phase C: 4.5-minute sustained build (270 seconds, 92% CPU, temp climbs 50 -> 84 °C)
        var loadEngagedBeforeHot = false
        var peakRPM = 0.0
        for sec in 1...270 {
            let temp = min(84.0, 50.0 + Double(sec) * 0.6)
            let eval = try step(cpuTemp: temp, cpuLoad: 92.0)
            if sec == 4 {
                // At 4s sustain, temp is only 52.4 °C yet load feedforward proactively spins up fan!
                #expect(eval.loadFloorFraction >= 0.45)
                loadEngagedBeforeHot = true
            }
            if case .applyTargets(let targets, _, _) = eval.action, let rpm = targets[0] {
                peakRPM = max(peakRPM, rpm)
            }
        }
        #expect(loadEngagedBeforeHot)
        #expect(abs(peakRPM - 4900.0) < 1.0)
        #expect(try client.readUInt(key: "F0Md", bypassInventory: true) == 1)
        #expect(abs((try client.readDouble(key: "F0Tg", bypassInventory: true)) - 4900.0) < 1.0)

        // Phase D: Build finishes (10% CPU, temp drops to 50 °C) -> 15s cooldown holds high RPM, then ramps down
        var rpmAt5sCooldown = 0.0
        var rpmAt35s = 0.0
        for sec in 1...35 {
            let eval = try step(cpuTemp: 50.0, cpuLoad: 10.0)
            if case .applyTargets(let targets, _, _) = eval.action, let rpm = targets[0] {
                if sec == 5 { rpmAt5sCooldown = rpm }
                if sec == 35 { rpmAt35s = rpm }
            }
        }
        #expect(abs(rpmAt5sCooldown - peakRPM) < 1e-6 && rpmAt5sCooldown > 4895.0, "Post-load 15s cooldown must keep fan flushing chassis heat")
        #expect(rpmAt35s < 4000.0, "Fan should smoothly spin down after cooldown")

        // Phase E: Sudden 96 °C thermal spike -> immediate emergency Max RPM bypass
        let emergencyEval = try step(cpuTemp: 96.0, cpuLoad: 95.0)
        #expect(emergencyEval.safetyDecision == .emergencyMax(reasons: [.dieCritical]))
        if case .applyTargets(let targets, _, let isEmergency) = emergencyEval.action {
            #expect(isEmergency)
            #expect(targets[0] == 4900.0)
        } else {
            Issue.record("Expected applyTargets on emergency")
        }

        // Phase F: 3 consecutive missing sensor ticks -> releases back to macOS automatic
        _ = try step(cpuTemp: nil, cpuLoad: 10.0)
        _ = try step(cpuTemp: nil, cpuLoad: 10.0)
        let faultEval = try step(cpuTemp: nil, cpuLoad: 10.0)
        #expect(faultEval.action == .releaseToAutomatic(reason: .sensorFault(consecutiveMisses: 3)))
        #expect(try client.readUInt(key: "F0Md", bypassInventory: true) == 0)
        #expect(try client.readUInt(key: "Ftst", bypassInventory: true) == 0)

        // Phase G: Silent returns to automatic below its cooling range.
        engine.setProfile(.silent)
        let silentEval = try step(cpuTemp: 69.0, cpuLoad: 85.0)
        #expect(silentEval.action == .releaseToAutomatic(reason: .silentProfile))
        _ = try step(cpuTemp: 70.0, cpuLoad: 0)
        #expect(handoff.lastAppliedTargets[0] == 1585)
        _ = try step(cpuTemp: 78.0, cpuLoad: 0)
        #expect(handoff.lastAppliedTargets[0] == 3353)
        let maxEval = try step(cpuTemp: 85.0, cpuLoad: 0)
        #expect(maxEval.safetyDecision == .normal)
        #expect(handoff.lastAppliedTargets[0] == 4900)
        _ = try step(cpuTemp: 67.0, cpuLoad: 0)
        #expect(!handoff.activeManualFans.isEmpty)
        _ = try step(cpuTemp: 66.9, cpuLoad: 0)
        #expect(handoff.activeManualFans.isEmpty)
    }

    @Test("SafetyPolicy clears battery/storage emergency latches if those sensors disappear (never stuck at 100%)")
    func safetyPolicySecondarySensorLossClearsLatch() {
        var policy = SafetyPolicy()

        // Trigger battery & storage emergencies while primary die is healthy
        let emergency = policy.evaluate(aggregates: ThermalAggregates(cpu: 55.0, storage: 78.0, battery: 58.0))
        #expect(emergency == .emergencyMax(reasons: [.batteryCritical, .storageCritical]))

        // Sensors vanish for 2 ticks -> still latched (brief glitch tolerance)
        #expect(policy.evaluate(aggregates: ThermalAggregates(cpu: 55.0, storage: nil, battery: nil))
            == .emergencyMax(reasons: [.batteryCritical, .storageCritical]))
        #expect(policy.evaluate(aggregates: ThermalAggregates(cpu: 55.0, storage: nil, battery: nil))
            == .emergencyMax(reasons: [.batteryCritical, .storageCritical]))

        // 3rd consecutive missing tick -> clears stale latches instead of staying stuck at 100%
        #expect(policy.evaluate(aggregates: ThermalAggregates(cpu: 55.0, storage: nil, battery: nil)) == .normal)
        #expect(policy.activeEmergencies.isEmpty)
    }

    @Test("FanHandoff.acquire aborts immediately on sleep/shutdown signal and rolls back Ftst=0")
    func fanHandoffAbortsCleanly() {
        let transport = makeM4Transport(fanCount: 1, includeFtst: true)
        let clock = VirtualHandoffClock()
        let shouldAbort = Mutex(false)

        // Firmware never accepts F0Md=1; flip abort after 3 attempts
        let attempts = Mutex(0)
        transport.setWriteInterceptor { key, bytes, _ in
            if key == "F0Md", bytes.first == 1 {
                let count = attempts.withLock { c -> Int in
                    c += 1
                    return c
                }
                if count >= 3 {
                    shouldAbort.withLock { $0 = true }
                }
                return .storeCustom([0])
            }
            return .accept
        }

        let client = SMCClient(transport: transport)
        let handoff = FanHandoff(client: client, clock: clock)

        #expect(throws: FanHandoffError.handoffAborted) {
            try handoff.acquire(targets: [0: 3000.0]) {
                shouldAbort.withLock { $0 }
            }
        }

        // Must have aborted well before the 20s budget and rolled back Ftst = 0
        #expect(clock.nowSeconds < 2.0)
        #expect((try? client.readUInt(key: "Ftst", bypassInventory: true)) == 0)
        #expect((try? client.readUInt(key: "F0Md", bypassInventory: true)) == 0)
    }
}
