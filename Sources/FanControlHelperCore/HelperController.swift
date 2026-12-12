import Foundation
import HardwareSMC
import HelperXPC
import Synchronization
import ThermalControlCore

/// Central thread-safe orchestrator for `FanControlHelper`.
/// Coordinates:
/// - Single-owner `SessionRegistry` + 15s heartbeat watchdog
/// - `FanHandoff` (M1–M4 `Ftst`, M5 `F*md`, Intel `FS! `)
/// - Independent root `RootThermalFloor` (95 °C emergency max, 0 SMC reads when idle)
/// - `StartupFanReconcile` (orphan manual fan recovery after `SIGKILL`)
/// - System Sleep/Wake (`WillSleep` → release + pause, `DidWake` → invalidate + `[0, 1, 3]s` reapply)
/// - Clean `SIGTERM` / `SIGINT` shutdown
public final class HelperController: Sendable {
    public struct Config: Sendable, Equatable {
        public let heartbeatTimeoutSeconds: Double
        public let watchdogIntervalSeconds: Double
        public let thermalFloorConfig: RootThermalFloor.Config
        public let wakeReapplyDelaysSeconds: [Double]

        public init(
            heartbeatTimeoutSeconds: Double = HelperXPCConstants.defaultHeartbeatTimeoutSeconds,
            watchdogIntervalSeconds: Double = 5.0,
            thermalFloorConfig: RootThermalFloor.Config = RootThermalFloor.Config(),
            wakeReapplyDelaysSeconds: [Double] = [0.0, 1.0, 3.0]
        ) {
            self.heartbeatTimeoutSeconds = max(1.0, heartbeatTimeoutSeconds)
            self.watchdogIntervalSeconds = max(0.1, watchdogIntervalSeconds)
            self.thermalFloorConfig = thermalFloorConfig
            self.wakeReapplyDelaysSeconds = wakeReapplyDelaysSeconds
        }
    }

    private struct State: Sendable {
        var sessions: SessionRegistry
        var thermalFloor: RootThermalFloor
        var emergencyMaxApplied = false
        var startupCheckPending = false
        var isSleeping: Bool = false
        var isTerminating: Bool = false
        var inFlightTakeovers: Int = 0
        var wakeGeneration: UInt64 = 0
        var lifecycleGeneration: UInt64 = 0
        var lastError: String?
    }

    private struct TimerBox: @unchecked Sendable {
        var watchdogTimer: DispatchSourceTimer?
        var thermalTimer: DispatchSourceTimer?
    }

    public let config: Config
    private let smcClient: SMCClient
    private let handoff: FanHandoff
    private let clock: any HandoffClock
    private let thermalSource: any ThermalFloorTemperatureSource
    private let onWakeInvalidateSensors: (@Sendable () -> Void)?
    private let wakeScheduler: @Sendable (Double, @escaping @Sendable () -> Void) -> Void
    private let helperPID: Int32

    private let state: Mutex<State>
    private let hardwareLock = Mutex<Void>(())
    private let abortTakeover = Mutex<Bool>(false)
    private let timers = Mutex(TimerBox())
    private let timerQueue = DispatchQueue(label: "com.fanpulse.helper.timers", qos: .utility)

    public init(
        smcClient: SMCClient,
        handoff: FanHandoff,
        thermalSource: any ThermalFloorTemperatureSource,
        clock: any HandoffClock = SystemHandoffClock(),
        config: Config = Config(),
        onWakeInvalidateSensors: (@Sendable () -> Void)? = nil,
        wakeScheduler: (@Sendable (Double, @escaping @Sendable () -> Void) -> Void)? = nil,
        helperPID: Int32 = getpid()
    ) {
        self.config = config
        self.smcClient = smcClient
        self.handoff = handoff
        self.clock = clock
        self.thermalSource = thermalSource
        self.onWakeInvalidateSensors = onWakeInvalidateSensors
        self.helperPID = helperPID
        self.state = Mutex(
            State(
                sessions: SessionRegistry(heartbeatTimeoutSeconds: config.heartbeatTimeoutSeconds),
                thermalFloor: RootThermalFloor(config: config.thermalFloorConfig)
            )
        )
        if let customScheduler = wakeScheduler {
            self.wakeScheduler = customScheduler
        } else {
            let queue = self.timerQueue
            self.wakeScheduler = { delay, block in
                if delay <= 0 {
                    queue.async(execute: block)
                } else {
                    queue.asyncAfter(deadline: .now() + delay, execute: block)
                }
            }
        }
    }

    deinit {
        stopBackgroundTimers()
    }

    // MARK: - Startup & Lifecycle

    /// Runs once on daemon startup to clean up any orphaned manual fan locks left by a previous crash or `SIGKILL`.
    @discardableResult
    public func reconcileOnStartup() -> StartupReconcileOutcome {
        let outcome = hardwareLock.withLock { _ in
            StartupFanReconcile.reconcile(client: smcClient, handoff: handoff)
        }
        state.withLock { s in
            if case .reconcilePendingRetry(_, let stuck, _) = outcome {
                s.startupCheckPending = !handoff.isReleasePending
                s.lastError = s.startupCheckPending
                    ? "Startup fan verification pending retry"
                    : "Startup release pending retry for fans \(stuck)"
            } else if s.startupCheckPending {
                s.startupCheckPending = false
                s.lastError = nil
            }
        }
        return outcome
    }

    /// Starts periodic background timers for heartbeat watchdog (5s) and root `ThermalFloor` (1s).
    public func startBackgroundTimers() {
        timers.withLock { box in
            if box.watchdogTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                let intervalMs = max(50, Int(config.watchdogIntervalSeconds * 1000.0))
                timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs))
                timer.setEventHandler { [weak self] in
                    self?.watchdogTick()
                }
                timer.resume()
                box.watchdogTimer = timer
            }

            if box.thermalTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                let intervalMs = max(50, Int(config.thermalFloorConfig.checkIntervalSeconds * 1000.0))
                timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs))
                timer.setEventHandler { [weak self] in
                    self?.thermalFloorTick()
                }
                timer.resume()
                box.thermalTimer = timer
            }
        }
    }

    /// Stops background timers without altering hardware fan state.
    public func stopBackgroundTimers() {
        timers.withLock { box in
            box.watchdogTimer?.cancel()
            box.watchdogTimer = nil
            box.thermalTimer?.cancel()
            box.thermalTimer = nil
        }
    }

    /// Clean shutdown handler (`SIGTERM` / `SIGINT`):
    /// Immediately signals any in-flight `FanHandoff` takeover to abort, stops timers,
    /// clears active session, and releases all fans to macOS automatic.
    @discardableResult
    public func terminate() -> FanReleaseResult {
        abortTakeover.withLock { $0 = true }
        stopBackgroundTimers()
        state.withLock { s in
            s.isTerminating = true
            s.wakeGeneration &+= 1
            s.lifecycleGeneration &+= 1
            _ = s.sessions.release(connectionID: nil, force: true)
            s.thermalFloor.reset()
        }
        return hardwareLock.withLock { _ in
            handoff.release()
        }
    }

    // MARK: - XPC Command Handlers

    public func setFanTargets(
        connectionID: UUID,
        pid: Int32,
        targets: [Int: Double]
    ) -> HelperCommandResponse {
        enum PreflightResult {
            case respond(HelperCommandResponse)
            case proceed(generation: UInt64)
        }

        let preflight: PreflightResult = state.withLock { s in
            if s.isTerminating {
                return .respond(makeErrorResponse(
                    code: .helperTerminating,
                    message: "Helper is shutting down",
                    state: s
                ))
            }

            guard !targets.isEmpty else {
                return .respond(makeErrorResponse(
                    code: .invalidTargets,
                    message: "Target dictionary must not be empty",
                    state: s
                ))
            }
            for (fanIndex, rpm) in targets {
                guard fanIndex >= 0, rpm.isFinite, rpm >= 0 else {
                    return .respond(makeErrorResponse(
                        code: .invalidTargets,
                        message: "Invalid fan target (\(fanIndex): \(rpm))",
                        state: s
                    ))
                }
            }

            if s.isSleeping {
                return .respond(makeErrorResponse(
                    code: .systemSleeping,
                    message: "Fan writes are paused while system is sleeping",
                    state: s
                ))
            }

            if s.startupCheckPending || handoff.isReleasePending {
                return .respond(makeErrorResponse(
                    code: .releasePending,
                    message: "Waiting for automatic fan control verification",
                    state: s
                ))
            }

            // A failed emergency command must not acknowledge or queue a new client target.
            if s.thermalFloor.isOverrideActive && !s.emergencyMaxApplied {
                return .respond(makeErrorResponse(
                    code: .handoffFailed, message: s.lastError ?? "Emergency max RPM pending", state: s
                ))
            }

            let now = clock.nowSeconds
            switch s.sessions.acquireOrUpdate(
                connectionID: connectionID,
                pid: pid,
                targets: targets,
                nowSeconds: now
            ) {
            case .rejectedOwnedByAnother(let ownerPID, _):
                return .respond(makeErrorResponse(
                    code: .sessionOwnedByAnotherClient,
                    message: "Manual fan control is currently owned by PID \(ownerPID)",
                    state: s
                ))

            case .granted:
                break
            }

            // If Root ThermalFloor emergency override is active, keep fans pinned to 100% Max RPM
            // while recording the client's requested targets for restoration once temp < 90 °C.
            if s.thermalFloor.isOverrideActive {
                let applied = handoff.lastAppliedTargets
                return .respond(HelperCommandResponse(
                    ok: true,
                    appliedTargets: applied,
                    errorCode: nil,
                    errorMessage: nil,
                    state: makeSnapshot(from: s)
                ))
            }

            s.inFlightTakeovers += 1
            return .proceed(generation: s.lifecycleGeneration)
        }

        guard case .proceed(let expectedGeneration) = preflight else {
            if case .respond(let response) = preflight {
                return response
            }
            fatalError("Unreachable")
        }

        defer {
            state.withLock { s in
                s.inFlightTakeovers = max(0, s.inFlightTakeovers - 1)
            }
        }

        // Execute potentially long (up to 20s) hardware takeover OUTSIDE `state` lock
        // so sleep/terminate handlers can immediately abort it without blocking.
        let acquireResult: Result<[Int: Double], any Error> = hardwareLock.withLock { _ in
            // The thermal timer may have taken priority while this command waited.
            if state.withLock({ $0.thermalFloor.isOverrideActive }) {
                return .failure(HelperXPCError.remoteError(code: .handoffFailed, message: "Emergency max RPM took priority"))
            }
            do {
                let applied = try handoff.acquire(targets: targets) { [weak self] in
                    self?.shouldAbortTakeover(expectedGeneration: expectedGeneration) ?? true
                }
                return .success(applied)
            } catch {
                return .failure(error)
            }
        }

        // Verify lifecycle state did not change (e.g. sleep/terminate/release) while acquiring.
        let needsLateRelease: Bool = state.withLock { s in
            if s.isTerminating || s.isSleeping || s.lifecycleGeneration != expectedGeneration {
                return true
            }
            return false
        }

        if needsLateRelease {
            if case .success = acquireResult {
                _ = hardwareLock.withLock { _ in handoff.release() }
            }
            return state.withLock { s in
                if s.isTerminating {
                    return makeErrorResponse(code: .helperTerminating, message: "Helper is shutting down", state: s)
                }
                if s.isSleeping {
                    return makeErrorResponse(code: .systemSleeping, message: "Fan writes are paused while system is sleeping", state: s)
                }
                return makeErrorResponse(code: .handoffFailed, message: "Fan handoff superseded by lifecycle change", state: s)
            }
        }

        return state.withLock { s in
            if s.thermalFloor.isOverrideActive && s.emergencyMaxApplied {
                return HelperCommandResponse(ok: true, appliedTargets: handoff.lastAppliedTargets, state: makeSnapshot(from: s))
            }
            switch acquireResult {
            case .success(let applied):
                _ = s.sessions.recordHeartbeat(connectionID: connectionID, nowSeconds: clock.nowSeconds)
                s.lastError = nil
                return HelperCommandResponse(
                    ok: true,
                    appliedTargets: applied,
                    errorCode: nil,
                    errorMessage: nil,
                    state: makeSnapshot(from: s)
                )

            case .failure(let error):
                // A pending release must not be held open by client heartbeats.
                if handoff.activeManualFans.isEmpty || handoff.isReleasePending {
                    _ = s.sessions.release(connectionID: connectionID)
                }
                let errMsg = String(describing: error)
                s.lastError = errMsg
                return makeErrorResponse(
                    code: .handoffFailed,
                    message: errMsg,
                    state: s
                )
            }
        }
    }

    public func heartbeat(connectionID: UUID, pid: Int32) -> HelperCommandResponse {
        state.withLock { s in
            if s.isTerminating {
                return makeErrorResponse(
                    code: .helperTerminating,
                    message: "Helper is shutting down",
                    state: s
                )
            }

            let now = clock.nowSeconds
            if s.sessions.recordHeartbeat(connectionID: connectionID, nowSeconds: now) {
                return HelperCommandResponse(
                    ok: true,
                    appliedTargets: handoff.lastAppliedTargets,
                    state: makeSnapshot(from: s)
                )
            }

            if let owner = s.sessions.activeSession {
                return makeErrorResponse(
                    code: .sessionOwnedByAnotherClient,
                    message: "Session owned by PID \(owner.ownerPID), not PID \(pid)",
                    state: s
                )
            }

            return makeErrorResponse(
                code: .noActiveSession,
                message: "No active manual control session",
                state: s
            )
        }
    }

    public func restoreAutomatic(connectionID: UUID, pid: Int32) -> HelperCommandResponse {
        enum RestorePlan {
            case respond(HelperCommandResponse)
            case releaseHardware
        }

        let plan: RestorePlan = state.withLock { s in
            if s.isTerminating {
                return .respond(makeErrorResponse(
                    code: .helperTerminating,
                    message: "Helper is shutting down",
                    state: s
                ))
            }

            if let owner = s.sessions.activeSession, owner.connectionID != connectionID {
                return .respond(makeErrorResponse(
                    code: .sessionOwnedByAnotherClient,
                    message: "Cannot restore: session owned by PID \(owner.ownerPID), not PID \(pid)",
                    state: s
                ))
            }

            _ = s.sessions.release(connectionID: connectionID)
            s.lifecycleGeneration &+= 1

            // If Root ThermalFloor is actively overriding (>= 95 °C), maintain emergency Max RPM
            // until temperature drops < 90 °C (at which point ThermalFloor will release to Auto).
            if s.thermalFloor.isOverrideActive {
                return .respond(HelperCommandResponse(
                    ok: true,
                    appliedTargets: handoff.lastAppliedTargets,
                    state: makeSnapshot(from: s)
                ))
            }

            return .releaseHardware
        }

        guard case .releaseHardware = plan else {
            if case .respond(let response) = plan { return response }
            fatalError("Unreachable")
        }

        let releaseResult = hardwareLock.withLock { _ in handoff.release() }
        return state.withLock { s in
            switch releaseResult {
            case .released:
                s.lastError = nil
                return HelperCommandResponse(
                    ok: true,
                    appliedTargets: [:],
                    state: makeSnapshot(from: s)
                )
            case .pendingRetry(let stuck):
                let msg = "Release pending retry for fans \(stuck)"
                s.lastError = msg
                return makeErrorResponse(
                    code: .releasePending,
                    message: msg,
                    state: s
                )
            }
        }
    }

    public func getHelperState() -> HelperStateSnapshot {
        state.withLock { makeSnapshot(from: $0) }
    }

    /// Invoked immediately by XPC `invalidationHandler` when a client crashes or disconnects.
    public func handleConnectionInvalidated(connectionID: UUID) {
        let shouldRelease: Bool = state.withLock { s in
            guard s.sessions.release(connectionID: connectionID) else {
                return false
            }
            s.lifecycleGeneration &+= 1
            // If ThermalFloor override is active, keep emergency Max RPM until temp drops < 90 °C;
            // once cleared, ThermalFloor will see no active session and return to Auto.
            return !s.thermalFloor.isOverrideActive && !s.isSleeping
        }

        if shouldRelease {
            if case .pendingRetry(let stuck) = hardwareLock.withLock({ _ in handoff.release() }) {
                state.withLock { s in
                    s.lastError = "Connection-invalidation release pending retry for fans \(stuck)"
                }
            }
        }
    }

    // MARK: - Periodic Watchdog & Root ThermalFloor Ticks

    /// Watchdog tick (every 5s in production):
    /// 1. Expires any session whose heartbeat is older than `heartbeatTimeoutSeconds` (15s) and releases fans.
    /// 2. Retries any `releasePending` fan handoff.
    public func watchdogTick() {
        let (shouldReleaseExpired, shouldRetryPending): (Bool, Bool) = state.withLock { s in
            guard !s.isTerminating else { return (false, false) }

            let now = clock.nowSeconds
            var expiredRelease = false
            if !s.isSleeping,
               s.inFlightTakeovers == 0,
               s.sessions.expireIfTimedOut(nowSeconds: now) != nil {
                s.lifecycleGeneration &+= 1
                if !s.thermalFloor.isOverrideActive {
                    expiredRelease = true
                }
            }

            let retryPending = !expiredRelease
                && !s.isSleeping
                && !s.sessions.hasActiveSession
                && !s.thermalFloor.isOverrideActive
            return (expiredRelease, retryPending)
        }

        if shouldReleaseExpired {
            if case .pendingRetry(let stuck) = hardwareLock.withLock({ _ in handoff.release() }) {
                state.withLock { s in
                    s.lastError = "Watchdog timeout release pending retry for fans \(stuck)"
                }
            }
        } else if shouldRetryPending {
            if state.withLock({ $0.startupCheckPending }) {
                smcClient.invalidateCaches()
                reconcileOnStartup()
                return
            }
            switch hardwareLock.withLock({ _ in handoff.retryPendingReleaseIfNeeded() }) {
            case .pendingRetry(let stuck)?:
                state.withLock { s in
                    s.lastError = "Pending release retry still stuck for fans \(stuck)"
                }
            case .released?:
                // The retry finished the release: the earlier "pending retry" error no longer holds.
                state.withLock { s in
                    s.lastError = nil
                }
            case nil:
                break
            }
        }
    }

    /// Root `ThermalFloor` tick (every 1s in production):
    /// Performs **0 SMC reads** when there is no active manual hold and no active override.
    @discardableResult
    public func thermalFloorTick() -> ThermalFloorAction {
        enum HardwareOp {
            case none
            case engageMax(generation: UInt64)
            case restoreTargets([Int: Double], generation: UInt64)
            case releaseToAuto(reason: String)
        }

        let shouldSample: Bool = state.withLock { s in
            guard !s.isTerminating, !s.isSleeping else {
                return false
            }
            if !s.sessions.hasActiveSession && !s.thermalFloor.isOverrideActive {
                s.thermalFloor.reset()
                return false
            }
            return true
        }
        guard shouldSample else {
            return .idleSkipped
        }

        // Perform SMC/sensor read OUTSIDE `state` lock so sleep/terminate/status calls never block.
        let sampledTemp = thermalSource.readCriticalMaxCelsius()

        let (action, op): (ThermalFloorAction, HardwareOp) = state.withLock { s in
            guard !s.isTerminating, !s.isSleeping else {
                return (.idleSkipped, .none)
            }

            let hasActiveHold = s.sessions.hasActiveSession
            let action = s.thermalFloor.evaluate(hasActiveHold: hasActiveHold, currentTemp: sampledTemp)

            switch action {
            case .idleSkipped, .nominal:
                return (action, .none)

            case .maintainEmergencyMax:
                return (action, s.emergencyMaxApplied ? .none : .engageMax(generation: s.lifecycleGeneration))

            case .engageEmergencyMax:
                s.emergencyMaxApplied = false
                return (action, .engageMax(generation: s.lifecycleGeneration))

            case .clearEmergency:
                s.emergencyMaxApplied = false
                if let session = s.sessions.activeSession {
                    return (action, .restoreTargets(session.requestedTargets, generation: s.lifecycleGeneration))
                } else {
                    return (action, .releaseToAuto(reason: "Post-ThermalFloor"))
                }

            case .sensorFaultFallbackToAuto(let misses):
                s.emergencyMaxApplied = false
                _ = s.sessions.release(connectionID: nil, force: true)
                s.lifecycleGeneration &+= 1
                s.lastError = "Root ThermalFloor sensor fault (\(misses) consecutive misses) — released to macOS Auto"
                return (action, .releaseToAuto(reason: "Sensor-fault fallback"))
            }
        }

        switch op {
        case .none:
            break
        case .engageMax(let gen):
            applyEmergencyMax(expectedGeneration: gen)
        case .restoreTargets(let targets, let gen):
            let res: Result<Void, any Error> = hardwareLock.withLock { _ in
                do {
                    _ = try handoff.acquire(targets: targets) { [weak self] in
                        self?.shouldAbortTakeover(expectedGeneration: gen) ?? true
                    }
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }
            state.withLock { s in
                switch res {
                case .success:
                    s.lastError = nil
                case .failure(let error):
                    s.lastError = "Failed to restore client targets after ThermalFloor clear: \(error)"
                }
            }
        case .releaseToAuto(let reason):
            if case .pendingRetry(let stuck) = hardwareLock.withLock({ _ in handoff.release() }) {
                state.withLock { s in
                    s.lastError = "\(reason) release pending retry for fans \(stuck)"
                }
            }
        }

        return action
    }

    // MARK: - System Sleep / Wake

    /// Called synchronously on `kIOMessageSystemWillSleep` before `IOAllowPowerChange`.
    /// Immediately signals any in-flight `FanHandoff` takeover to abort, then releases all fans
    /// to macOS automatic control while preserving the active session targets for wake reapply.
    @discardableResult
    public func handleSystemWillSleep() -> FanReleaseResult {
        abortTakeover.withLock { $0 = true }
        let isTerminating: Bool = state.withLock { s in
            s.isSleeping = true
            s.emergencyMaxApplied = false
            s.wakeGeneration &+= 1
            s.lifecycleGeneration &+= 1
            return s.isTerminating
        }
        guard !isTerminating else { return .released }
        return hardwareLock.withLock { _ in handoff.release() }
    }

    /// Called on `kIOMessageSystemHasPoweredOn`:
    /// 1. Invalidates SMC key caches, sensor discovery caches, and `FanHandoff` capabilities.
    /// 2. Refreshes active session heartbeat timestamp (so sleep duration doesn't trigger false timeout).
    /// 3. Schedules target reapply at `[0, 1, 3]` seconds if a hold or override is active.
    public func handleSystemDidWake() {
        let (generation, shouldScheduleReapply, delays): (UInt64, Bool, [Double]) = state.withLock { s in
            guard !s.isTerminating else { return (s.wakeGeneration, false, []) }

            smcClient.invalidateCaches()
            handoff.invalidateCapabilities()
            onWakeInvalidateSensors?()

            s.isSleeping = false
            s.wakeGeneration &+= 1
            s.lifecycleGeneration &+= 1
            let gen = s.wakeGeneration

            // Refresh heartbeat on wake so time spent asleep does not immediately expire the session.
            if let active = s.sessions.activeSession {
                _ = s.sessions.recordHeartbeat(connectionID: active.connectionID, nowSeconds: clock.nowSeconds)
            }

            let needsReapply = s.sessions.hasActiveSession || s.thermalFloor.isOverrideActive
            return (gen, needsReapply, config.wakeReapplyDelaysSeconds)
        }

        abortTakeover.withLock { $0 = false }

        guard shouldScheduleReapply else { return }

        for delay in delays {
            wakeScheduler(delay) { [weak self] in
                self?.reapplyAfterWake(expectedGeneration: generation)
            }
        }
    }

    /// Executes a single wake reapply pass if the wake generation is still current and not sleeping/terminating.
    public func reapplyAfterWake(expectedGeneration: UInt64) {
        enum WakeOp {
            case none
            case emergencyMax(lifecycleGen: UInt64)
            case restoreTargets([Int: Double], lifecycleGen: UInt64)
        }

        let op: WakeOp = state.withLock { s in
            guard !s.isTerminating,
                  !s.isSleeping,
                  s.wakeGeneration == expectedGeneration
            else {
                return .none
            }

            if s.thermalFloor.isOverrideActive {
                return .emergencyMax(lifecycleGen: s.lifecycleGeneration)
            }

            guard let session = s.sessions.activeSession else {
                return .none
            }
            return .restoreTargets(session.requestedTargets, lifecycleGen: s.lifecycleGeneration)
        }

        switch op {
        case .none:
            return
        case .emergencyMax(let lifecycleGen):
            applyEmergencyMax(expectedGeneration: lifecycleGen)
        case .restoreTargets(let targets, let lifecycleGen):
            let res: Result<Void, any Error> = hardwareLock.withLock { _ in
                do {
                    _ = try handoff.acquire(targets: targets) { [weak self] in
                        self?.shouldAbortTakeover(expectedGeneration: lifecycleGen) ?? true
                    }
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }
            state.withLock { s in
                switch res {
                case .success:
                    s.lastError = nil
                case .failure(let error):
                    s.lastError = "Wake reapply failed: \(error)"
                }
            }
        }
    }

    // MARK: - Private Helpers

    private func shouldAbortTakeover(expectedGeneration: UInt64) -> Bool {
        if abortTakeover.withLock({ $0 }) {
            return true
        }
        return state.withLock { s in
            s.isTerminating || s.isSleeping || s.lifecycleGeneration != expectedGeneration
        }
    }

    private func applyEmergencyMax(expectedGeneration: UInt64) {
        let res: Result<Void, any Error> = hardwareLock.withLock { _ in
            do {
                let caps = try handoff.detectCapabilities()
                var maxTargets: [Int: Double] = [:]
                for fan in caps.fans {
                    maxTargets[fan.index] = fan.maxRPM
                }
                _ = try handoff.acquire(targets: maxTargets) { [weak self] in
                    self?.shouldAbortTakeover(expectedGeneration: expectedGeneration) ?? true
                }
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        state.withLock { s in
            guard s.lifecycleGeneration == expectedGeneration, s.thermalFloor.isOverrideActive else { return }
            switch res {
            case .success:
                s.emergencyMaxApplied = true
                s.lastError = nil
            case .failure(let error):
                s.emergencyMaxApplied = false
                s.lastError = "Root ThermalFloor emergency max failed: \(error)"
            }
        }
    }

    private func makeSnapshot(from s: State) -> HelperStateSnapshot {
        HelperStateSnapshot(
            protocolVersion: HelperXPCConstants.protocolVersion,
            hasActiveHold: s.sessions.hasActiveSession,
            ownerPID: s.sessions.activeSession?.ownerPID ?? 0,
            appliedTargets: handoff.lastAppliedTargets,
            thermalFloorActive: s.thermalFloor.isOverrideActive && s.emergencyMaxApplied,
            thermalFloorMaxCelsius: s.thermalFloor.lastObservedCelsius,
            isSleeping: s.isSleeping,
            releasePending: s.startupCheckPending || handoff.isReleasePending,
            isTerminating: s.isTerminating,
            lastError: s.lastError,
            helperPID: helperPID
        )
    }

    private func makeErrorResponse(
        code: HelperXPCErrorCode,
        message: String,
        state s: State
    ) -> HelperCommandResponse {
        HelperCommandResponse(
            ok: false,
            appliedTargets: handoff.lastAppliedTargets,
            errorCode: code,
            errorMessage: message,
            state: makeSnapshot(from: s)
        )
    }
}
