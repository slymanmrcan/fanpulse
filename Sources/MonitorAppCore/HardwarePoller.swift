import Foundation
import HardwareSensors
import HelperXPC
import LoadSampler
import ThermalControlCore

package struct FanSpeedFault: Sendable, Equatable {
    package let index: Int
    package let targetRPM: Double
    package let actualRPM: Double
}

private extension FanSystemSnapshot {
    // Match FanHandoff's readback. A previous target RPM may still be visible in auto.
    var reportsAutomatic: Bool {
        !fans.isEmpty && (!hasFtst || ftstValue == 0) && fans.allSatisfy { fan in
            fan.mode == 0 || (fan.mode == 3 && fan.modeKey == "F\(fan.index)Md")
        }
    }

    var reportsManual: Bool {
        fans.contains { $0.mode == 1 } || (ftstValue ?? 0) != 0
    }
}

/// Immutable telemetry + control snapshot emitted by `HardwarePoller` to the UI layer.
public struct MonitorSnapshot: Sendable, Equatable {
    public let timestamp: TimeInterval
    public let temperatures: [TemperatureReading]
    public let fanSystem: FanSystemSnapshot
    public let load: SystemLoadSnapshot
    public let powerSource: PowerSource
    public let profileMode: ProfileMode
    public let evaluation: ControlEvaluation?
    public let appliedTargetsRPM: [Int: Double]
    public let helperState: HelperStateSnapshot?
    public let helperError: String?
    public let effectivePollIntervalSeconds: Double?
    /// Sensor, fan speed or automatic handoff warning for the local telemetry log.
    public let sensorWarning: String?
    package var fanSpeedFault: FanSpeedFault?

    public init(
        timestamp: TimeInterval,
        temperatures: [TemperatureReading],
        fanSystem: FanSystemSnapshot,
        load: SystemLoadSnapshot,
        powerSource: PowerSource,
        profileMode: ProfileMode,
        evaluation: ControlEvaluation?,
        appliedTargetsRPM: [Int: Double],
        helperState: HelperStateSnapshot?,
        helperError: String?,
        effectivePollIntervalSeconds: Double?,
        sensorWarning: String? = nil
    ) {
        self.timestamp = timestamp
        self.temperatures = temperatures
        self.fanSystem = fanSystem
        self.load = load
        self.powerSource = powerSource
        self.profileMode = profileMode
        self.evaluation = evaluation
        self.appliedTargetsRPM = appliedTargetsRPM
        self.helperState = helperState
        self.helperError = helperError
        self.effectivePollIntervalSeconds = effectivePollIntervalSeconds
        self.sensorWarning = sensorWarning
    }

    public var primaryDieCelsius: Double? {
        evaluation?.aggregates.primaryDie ?? SensorAggregator.aggregate(temperatures).primaryDie
    }

    public var primaryFanRPM: Double? {
        fanSystem.fans.first?.actualRPM
    }

    package var automaticControlConfirmed: Bool {
        fanSystem.reportsAutomatic && appliedTargetsRPM.isEmpty
            && helperState?.hasActiveHold != true && helperState?.releasePending != true
            && helperState?.thermalFloorActive != true && sensorWarning != HardwarePoller.releasePendingWarning
    }

    package var silentCoolingRequested: Bool {
        guard profileMode == .silent, case .applyTargets(let targets, _, _) = evaluation?.action else { return false }
        return !targets.isEmpty
    }

    package var silentHandoffWarning: Bool {
        if silentCoolingRequested { return appliedTargetsRPM.isEmpty }
        return profileMode == .silent && !automaticControlConfirmed &&
            (!fanSystem.fans.isEmpty || sensorWarning == HardwarePoller.releasePendingWarning ||
             helperState?.hasActiveHold == true || helperState?.thermalFloorActive == true)
    }

    package var thermalWarning: Bool {
        if case .emergencyMax = evaluation?.safetyDecision { return true }
        return false
    }
}

/// Snapshot of bounded ring-buffer history for live SwiftUI Canvas charts.
public struct ChartHistorySnapshot: Sendable, Equatable {
    public let primaryTemp: [ThermalHistoryPoint]
    public let cpuTemp: [ThermalHistoryPoint]
    public let gpuTemp: [ThermalHistoryPoint]
    public let cpuLoad: [ThermalHistoryPoint]
    public let gpuLoad: [ThermalHistoryPoint]
    public let fanActualRPM: [ThermalHistoryPoint]
    public let fanTargetRPM: [ThermalHistoryPoint]
    public let estimatedMemoryBytes: Int

    public init(
        primaryTemp: [ThermalHistoryPoint] = [],
        cpuTemp: [ThermalHistoryPoint] = [],
        gpuTemp: [ThermalHistoryPoint] = [],
        cpuLoad: [ThermalHistoryPoint] = [],
        gpuLoad: [ThermalHistoryPoint] = [],
        fanActualRPM: [ThermalHistoryPoint] = [],
        fanTargetRPM: [ThermalHistoryPoint] = [],
        estimatedMemoryBytes: Int = 0
    ) {
        self.primaryTemp = primaryTemp
        self.cpuTemp = cpuTemp
        self.gpuTemp = gpuTemp
        self.cpuLoad = cpuLoad
        self.gpuLoad = gpuLoad
        self.fanActualRPM = fanActualRPM
        self.fanTargetRPM = fanTargetRPM
        self.estimatedMemoryBytes = estimatedMemoryBytes
    }
}

/// Background actor coordinating read-only hardware sampling, `ThermalControlEngine`,
/// fixed-memory `ThermalHistoryStore`, and privileged helper XPC writes/heartbeats.
public actor HardwarePoller {
    private let sensorReader: HardwareSensorReader
    private let loadSampler: SystemLoadSampler
    private let powerSourceProvider: any PowerSourceProvider
    private let telemetryLogger: TelemetryLogger?
    private var commandClient: (any FanCommandClient)?
    private var engine: ThermalControlEngine
    private var preferences: MonitorPreferences
    private var history: ThermalHistoryStore
    private var safetyPolicy: SafetyPolicy

    private var isPopoverVisible: Bool = false
    private var hasSeenFans = false
    private var hasActiveHold: Bool = false
    /// XPC circuit breaker: while `now < xpcBackoffUntil`, control ticks issue no XPC calls.
    private(set) var xpcBackoffUntil: TimeInterval?
    private(set) var xpcConsecutiveFailures: Int = 0
    private var helperProbeTask: Task<Void, Never>?
    private var helperProbeGeneration: Int = 0
    private var lastSentTargets: [Int: Double] = [:]
    private var targetWriteInFlight = false
    private var releaseInFlight = false
    private var releaseUnconfirmed = false
    private var checkSilentHandoff = true
    private var controlGeneration = 0
    private var speedMismatchSince: [Int: TimeInterval] = [:]
    private static let speedMismatchSeconds = 10.0
    private static let maximumSampleGap = 1.5 * HelperXPCConstants.defaultHeartbeatIntervalSeconds
    private var lastHeartbeatTime: TimeInterval?
    private var lastTickTime: TimeInterval?
    // Normally 1–5 readings per CPU sample. Bound memory even if the sampler stalls.
    private var processSamples = RingBuffer<(Date, Double)>(capacity: 64)
    private var lastHelperState: HelperStateSnapshot?
    private var lastHelperError: String?
    private var consecutiveEmptyTemperatureTicks: Int = 0
    private var lastRediscoveryTime: TimeInterval?

    public let heartbeatIntervalSeconds: Double

    /// Warning code attached to snapshots / telemetry while no temperature sensor can be read.
    public static let noTemperatureSensorsWarning = "noTemperatureSensors"
    static let releasePendingWarning = "automaticReleasePending"
    /// Empty temperature reads tolerated before the cached SMC key discovery is thrown away.
    public static let emptyTicksBeforeRediscovery = 3
    /// Minimum spacing between forced rediscoveries (avoids re-scanning `#KEY` every tick on
    /// hardware that genuinely exposes no temperature sensors).
    public static let rediscoveryBackoffSeconds: Double = 30.0

    public init(
        sensorReader: HardwareSensorReader,
        loadSampler: SystemLoadSampler = SystemLoadSampler(),
        powerSourceProvider: any PowerSourceProvider = LivePowerSourceProvider(),
        commandClient: (any FanCommandClient)? = nil,
        preferences: MonitorPreferences = MonitorPreferences(),
        history: ThermalHistoryStore = ThermalHistoryStore(),
        heartbeatIntervalSeconds: Double = HelperXPCConstants.defaultHeartbeatIntervalSeconds,
        telemetryLogger: TelemetryLogger? = nil
    ) {
        self.sensorReader = sensorReader
        self.loadSampler = loadSampler
        self.powerSourceProvider = powerSourceProvider
        self.telemetryLogger = telemetryLogger
        self.commandClient = commandClient
        self.preferences = preferences
        self.engine = ThermalControlEngine(profile: preferences.resolvedThermalProfile())
        self.history = history
        self.safetyPolicy = SafetyPolicy()
        self.heartbeatIntervalSeconds = max(1.0, heartbeatIntervalSeconds)
    }

    public func setCommandClient(_ client: (any FanCommandClient)?) {
        self.commandClient = client
        resetXPCCircuitBreaker()
    }

    public func setPopoverVisible(_ visible: Bool) {
        self.isPopoverVisible = visible
    }

    /// Called on `NSWorkspace.didWakeNotification`: SMC key layout / sensor state may have changed
    /// across sleep, so drop cached discovery and filter history and rescan on the next tick.
    public func handleSystemWake() {
        // The helper discarded its pre-sleep session. Never renew an old target by heartbeat.
        controlGeneration &+= 1
        lastSentTargets.removeAll()
        lastHeartbeatTime = nil
        checkSilentHandoff = true
        processSamples.removeAll()
        speedMismatchSince.removeAll()
        sensorReader.invalidateDiscovery()
        consecutiveEmptyTemperatureTicks = 0
        lastRediscoveryTime = nil
        lastTickTime = nil
    }

    // Preserve cooling transitions between peaks. Fall back to a die-only read if
    // the control loop had no readings during this CPU window.
    package func takeProcessSamples() -> [(Date, Double)] {
        if !processSamples.isEmpty {
            defer { processSamples.removeAll() }
            return processSamples.orderedElements()
        }
        guard let readings = try? sensorReader.readTemperatures(lightweight: true),
              let die = SensorAggregator.aggregate(readings).primaryDie else { return [] }
        return [(Date(), die)]
    }

    /// Reads temperatures, and self-heals when reads keep coming back empty (e.g. a key discovery
    /// that was cached while the SMC was still unhealthy at boot).
    private func readTemperaturesWithRecovery(lightweight: Bool, now: TimeInterval) -> [TemperatureReading] {
        var temperatures = (try? sensorReader.readTemperatures(lightweight: lightweight)) ?? []
        guard temperatures.isEmpty else {
            consecutiveEmptyTemperatureTicks = 0
            return temperatures
        }

        consecutiveEmptyTemperatureTicks += 1
        let backoffElapsed = lastRediscoveryTime.map { now - $0 >= Self.rediscoveryBackoffSeconds } ?? true
        if consecutiveEmptyTemperatureTicks >= Self.emptyTicksBeforeRediscovery && backoffElapsed {
            lastRediscoveryTime = now
            sensorReader.invalidateDiscovery()
            temperatures = (try? sensorReader.readTemperatures(lightweight: lightweight)) ?? []
            if !temperatures.isEmpty {
                consecutiveEmptyTemperatureTicks = 0
            }
        }
        return temperatures
    }

    public func updatePreferences(_ newPreferences: MonitorPreferences) async {
        let previousMode = preferences.profileMode
        let previousCustom = preferences.customCurve
        let controlChanged = previousMode != newPreferences.profileMode ||
            preferences.automaticOnly != newPreferences.automaticOnly
        if newPreferences.profileMode == .silent && (controlChanged || newPreferences == preferences) {
            checkSilentHandoff = true
        }
        self.preferences = newPreferences

        if controlChanged || previousCustom != newPreferences.customCurve {
            engine.setProfile(newPreferences.resolvedThermalProfile())
            lastSentTargets.removeAll()
            speedMismatchSince.removeAll()
        }

        if (controlChanged && newPreferences.automaticOnly) || (newPreferences.profileMode == .silent && previousMode != .silent) {
            // A lock can arrive while the initial XPC takeover is still awaiting its reply.
            controlGeneration &+= 1
            if hasActiveHold || targetWriteInFlight {
                await releaseToAutomaticIfNeeded(bypassCircuitBreaker: true)
            }
        }
    }

    // Compare each tachometer with the previously acknowledged command. The current
    // tick's new command has not had time to affect the measured speed yet.
    private func checkFanSpeeds(_ fans: [FanSnapshot], now: TimeInterval) -> FanSpeedFault? {
        guard hasActiveHold, lastHelperError == nil, !fans.isEmpty,
              !preferences.automaticOnly else {
            speedMismatchSince.removeAll()
            return nil
        }
        for fan in fans {
            guard let target = lastSentTargets[fan.index],
                  abs(fan.actualRPM - target) > max(400, target * 0.20) ||
                    (target > 0 && fan.actualRPM <= 0) else {
                speedMismatchSince[fan.index] = nil
                continue
            }
            let since = speedMismatchSince[fan.index] ?? now
            speedMismatchSince[fan.index] = since
            if now - since >= Self.speedMismatchSeconds {
                return FanSpeedFault(index: fan.index, targetRPM: target, actualRPM: fan.actualRPM)
            }
        }
        return nil
    }

    public func currentEffectivePollInterval() -> Double? {
        effectivePollInterval(power: powerSourceProvider.currentPowerSource())
    }

    private func effectivePollInterval(power: PowerSource) -> Double? {
        let raw = preferences.pollingPolicy.effectiveInterval(
            powerSource: power,
            isAutomaticOnly: preferences.automaticOnly,
            isPopoverVisible: isPopoverVisible,
            menuBarOptions: preferences.menuBarDisplay
        )
        guard let raw else {
            // Keep checking for a failed handoff even if all menu metrics are hidden.
            return commandClient == nil ? nil : 5.0
        }
        if preferences.automaticOnly { return raw }
        if preferences.profileMode == .silent {
            return min(raw, 2.0, heartbeatIntervalSeconds)
        }
        return min(raw, heartbeatIntervalSeconds)
    }

    public func chartHistorySnapshot() -> ChartHistorySnapshot {
        ChartHistorySnapshot(
            primaryTemp: history.points(for: HistorySeriesID.primaryDieCelsius),
            cpuTemp: history.points(for: HistorySeriesID.cpuCelsius),
            gpuTemp: history.points(for: HistorySeriesID.gpuCelsius),
            cpuLoad: history.points(for: HistorySeriesID.cpuLoadPercent),
            gpuLoad: history.points(for: HistorySeriesID.gpuLoadPercent),
            fanActualRPM: history.points(for: HistorySeriesID.fanActualRPM(0)),
            fanTargetRPM: history.points(for: HistorySeriesID.fanTargetRPM(0)),
            estimatedMemoryBytes: history.estimatedMemoryBytes
        )
    }

    /// Executes a single deterministic poll + control + XPC tick.
    public func pollOnce(now: TimeInterval = Date().timeIntervalSinceReferenceDate) async -> MonitorSnapshot {
        let power = powerSourceProvider.currentPowerSource()
        let effectiveInterval = effectivePollInterval(power: power)

        let dt: Double
        if let prev = lastTickTime {
            // A sleep, a stalled poll or a clock jump is not continuous evidence.
            if now <= prev || now - prev > Self.maximumSampleGap { speedMismatchSince.removeAll() }
            dt = max(0.1, min(30.0, now - prev))
        } else {
            dt = effectiveInterval ?? 2.0
        }
        lastTickTime = now

        let useLightweightRead = !preferences.pollingPolicy.shouldPollFullSensorSuite(
            isAutomaticOnly: preferences.automaticOnly,
            isPopoverVisible: isPopoverVisible
        )
        let temperatures = readTemperaturesWithRecovery(lightweight: useLightweightRead, now: now)
        // The process sampler can drain this window at any await, including a slow XPC write.
        let aggregates = SensorAggregator.aggregate(temperatures)
        if let primary = aggregates.primaryDie {
            processSamples.append((Date(timeIntervalSinceReferenceDate: now), primary))
        }
        var fanSystem = (try? sensorReader.readFanSystem()) ?? FanSystemSnapshot(fans: [], hasFtst: false, ftstValue: nil)
        let load = loadSampler.sample()

        let fanBounds: [FanHardwareCapabilities.FanBounds] = fanSystem.fans.map {
            FanHardwareCapabilities.FanBounds(
                index: $0.index,
                minRPM: $0.minRPM,
                maxRPM: $0.maxRPM
            )
        }

        let fanModesByIndex: [Int: Int] = Dictionary(
            uniqueKeysWithValues: fanSystem.fans.compactMap { fan in
                fan.mode.map { (fan.index, $0) }
            }
        )

        func hasHardwareModeDrift(for targets: [Int: Double]) -> Bool {
            guard hasActiveHold else { return false }
            for fanIndex in targets.keys {
                if let mode = fanModesByIndex[fanIndex], mode != 1 {
                    return true
                }
            }
            return false
        }

        let evaluation: ControlEvaluation?
        var sensorWarning = temperatures.isEmpty ? Self.noTemperatureSensorsWarning : nil
        if !fanBounds.isEmpty { hasSeenFans = true }
        let validFans = !fanBounds.isEmpty && fanBounds.allSatisfy(\.hasValidLimits)
            && lastSentTargets.keys.allSatisfy { $0 < fanBounds.count }
        let speedFault = validFans ? checkFanSpeeds(fanSystem.fans, now: now) : nil

        switch preferences.automaticOnly ? .silent : preferences.profileMode {
        case _ where !validFans && !preferences.automaticOnly:
            // Never renew a stale hold or derive an emergency RPM from missing limits.
            // Keep thermal alerts and hysteresis without computing or sending any RPM.
            evaluation = engine.evaluate(ControlTickInput(readings: temperatures, load: load, fans: [], dt: dt))
            speedMismatchSince.removeAll()
            if hasSeenFans || !fanSystem.reportedZeroFans {
                sensorWarning = sensorWarning ?? "invalidFanTelemetry"
            }
            if preferences.profileMode == .silent {
                // Missing RPM limits prohibit targets, but mode keys can still be released.
                if hasActiveHold { sensorReader.invalidateDiscovery() }
                fanSystem = await verifySilentHandoff(fanSystem, now: now)
            } else if hasActiveHold {
                await releaseToAutomaticIfNeeded()
                sensorReader.invalidateDiscovery()
            }

        case _ where speedFault != nil:
            evaluation = engine.evaluate(ControlTickInput(readings: temperatures, load: load, fans: [], dt: dt))
            sensorWarning = "fanSpeedMismatch"
            var automatic = preferences
            automatic.profileMode = .silent
            automatic.automaticOnly = true
            await updatePreferences(automatic)

        case .silent, .balanced, .aggressiveBuild, .custom:
            let eval = engine.evaluate(ControlTickInput(readings: temperatures, load: load, fans: fanBounds, dt: dt))
            evaluation = eval

            switch eval.action {
            case .releaseToAutomatic:
                if preferences.profileMode == .silent || preferences.automaticOnly {
                    fanSystem = await verifySilentHandoff(fanSystem, now: now)
                    if releaseUnconfirmed || releaseInFlight || lastHelperState?.releasePending == true ||
                        (!fanSystem.fans.isEmpty && !fanSystem.reportsAutomatic) {
                        sensorWarning = Self.releasePendingWarning
                    }
                } else {
                    await releaseToAutomaticIfNeeded()
                }

            case .applyTargets(let targets, let shouldWrite, let isEmergency):
                let targetsChanged = shouldWrite
                    || !hasActiveHold
                    || isEmergency
                    || targets != lastSentTargets
                    || hasHardwareModeDrift(for: targets)
                if targetsChanged && !targets.isEmpty {
                    await sendTargets(targets, now: now)
                } else if hasActiveHold {
                    await sendHeartbeatIfDue(now: now)
                }
            }

        case .manual:
            let safetyDecision = safetyPolicy.evaluate(aggregates: aggregates)
            let isEmergency: Bool
            if case .emergencyMax = safetyDecision {
                isEmergency = true
            } else {
                isEmergency = false
            }

            if case .sensorFaultFallbackToAuto(let misses) = safetyDecision {
                evaluation = ControlEvaluation(
                    action: .releaseToAutomatic(reason: .sensorFault(consecutiveMisses: misses)),
                    aggregates: aggregates,
                    smoothedPrimaryCelsius: aggregates.primaryDie,
                    rateCelsiusPerSec: 0.0,
                    curveFraction: 0.0,
                    loadFloorFraction: 0.0,
                    rateBoostFraction: 0.0,
                    combinedFraction: 0.0,
                    safetyDecision: safetyDecision
                )
                await releaseToAutomaticIfNeeded()
            } else {
                var targets: [Int: Double] = [:]
                for fan in fanBounds {
                    let desired = isEmergency
                        ? fan.maxRPM
                        : (preferences.manualTargetsRPM[fan.index] ?? fan.minRPM)
                    targets[fan.index] = min(fan.maxRPM, max(fan.minRPM, desired))
                }
                let changed = !hasActiveHold
                    || isEmergency
                    || targets != lastSentTargets
                    || hasHardwareModeDrift(for: targets)
                evaluation = ControlEvaluation(
                    action: .applyTargets(targets: targets, shouldWrite: changed, isEmergency: isEmergency),
                    aggregates: aggregates,
                    smoothedPrimaryCelsius: aggregates.primaryDie,
                    rateCelsiusPerSec: 0.0,
                    curveFraction: 0.0,
                    loadFloorFraction: 0.0,
                    rateBoostFraction: 0.0,
                    combinedFraction: isEmergency ? 1.0 : 0.0,
                    safetyDecision: safetyDecision
                )
                if changed && !targets.isEmpty {
                    await sendTargets(targets, now: now)
                } else if hasActiveHold {
                    await sendHeartbeatIfDue(now: now)
                }
            }
        }

        // Only the helper can confirm a target. Requested values remain in evaluation.
        let appliedTargets = hasActiveHold && lastHelperError == nil ? lastSentTargets : [:]

        // Record into fixed-memory RingBuffer history
        if let primary = aggregates.primaryDie {
            history.record(seriesID: HistorySeriesID.primaryDieCelsius, value: primary, timestamp: now)
        }
        if let cpu = aggregates.cpu {
            history.record(seriesID: HistorySeriesID.cpuCelsius, value: cpu, timestamp: now)
        }
        if let gpu = aggregates.gpu {
            history.record(seriesID: HistorySeriesID.gpuCelsius, value: gpu, timestamp: now)
        }
        if let cpuPct = load.cpuPercent {
            history.record(seriesID: HistorySeriesID.cpuLoadPercent, value: cpuPct, timestamp: now)
        }
        if let gpuPct = load.gpuPercent {
            history.record(seriesID: HistorySeriesID.gpuLoadPercent, value: gpuPct, timestamp: now)
        }
        for fan in fanSystem.fans {
            history.record(seriesID: HistorySeriesID.fanActualRPM(fan.index), value: fan.actualRPM, timestamp: now)
            if let target = appliedTargets[fan.index] ?? fan.targetRPM {
                history.record(seriesID: HistorySeriesID.fanTargetRPM(fan.index), value: target, timestamp: now)
            }
        }

        var snapshot = MonitorSnapshot(
            timestamp: now,
            temperatures: temperatures,
            fanSystem: fanSystem,
            load: load,
            powerSource: power,
            profileMode: preferences.profileMode,
            evaluation: evaluation,
            appliedTargetsRPM: appliedTargets,
            helperState: lastHelperState,
            helperError: lastHelperError,
            effectivePollIntervalSeconds: effectiveInterval,
            sensorWarning: sensorWarning
        )
        snapshot.fanSpeedFault = speedFault
        telemetryLogger?.record(snapshot: snapshot)
        return snapshot
    }

    /// Returns the most recent helper XPC error message, if any.
    public func currentHelperError() -> String? {
        lastHelperError
    }

    /// Queries the privileged helper's live state (used by the Helper Status panel).
    public func refreshHelperState() async -> HelperStateSnapshot? {
        guard let client = commandClient else {
            lastHelperState = nil
            return nil
        }
        do {
            let state = try await client.getHelperState()
            recordXPCReachable()
            lastHelperState = state
            lastHelperError = state.lastError
            return state
        } catch {
            recordXPCFailure(error, now: lastTickTime ?? Date().timeIntervalSinceReferenceDate)
            lastHelperError = error.description
            return nil
        }
    }

    /// Restores macOS automatic fan control and invalidates the XPC connection.
    /// Called from `applicationShouldTerminate` with a 3-second deadline.
    /// Bypasses the XPC circuit breaker: a best-effort release is always attempted on exit.
    public func gracefulShutdown() async {
        await releaseToAutomaticIfNeeded(bypassCircuitBreaker: true)
        commandClient?.invalidate()
    }

    // MARK: - Private XPC Coordination

    private func verifySilentHandoff(_ fans: FanSystemSnapshot, now: TimeInterval) async -> FanSystemSnapshot {
        guard !releaseInFlight, commandClient != nil else { return fans }
        // Sample once on entry, wake or explicit reselection. Do not fight another
        // controller that takes over after a confirmed handoff.
        let helperReleasing = lastHelperState?.thermalFloorActive == true || lastHelperState?.releasePending == true
        let orphan = checkSilentHandoff && fans.reportsManual && !helperReleasing
        if fans.reportsAutomatic { checkSilentHandoff = false }
        if hasActiveHold || releaseUnconfirmed || orphan {
            guard xpcCallsAllowed(now: now) else { return fans }
            checkSilentHandoff = false
            await releaseToAutomaticIfNeeded()
            return (try? sensorReader.readFanSystem()) ?? fans
        }
        // The helper owns its emergency override and pending hardware retries.
        if (helperReleasing || lastHelperState?.hasActiveHold == true) && xpcCallsAllowed(now: now) {
            _ = await refreshHelperState()
        }
        return fans
    }

    private func sendTargets(_ targets: [Int: Double], now: TimeInterval) async {
        guard let client = commandClient else {
            lastHelperError = "Privileged helper bağlı değil (salt-okunur mod)"
            return
        }
        guard xpcCallsAllowed(now: now) else { return }
        let generation = controlGeneration
        targetWriteInFlight = true
        defer { targetWriteInFlight = false }
        do {
            let response = try await client.setFanTargets(targets)
            guard generation == controlGeneration else {
                if response.ok && preferences.profileMode == .silent {
                    await releaseToAutomaticIfNeeded(bypassCircuitBreaker: true)
                }
                return
            }
            recordXPCReachable()
            lastHelperState = response.state
            if response.ok {
                releaseUnconfirmed = false
                hasActiveHold = response.state.hasActiveHold
                lastSentTargets = response.appliedTargets
                lastHeartbeatTime = now
                lastHelperError = response.state.lastError
            } else {
                lastSentTargets.removeAll()
                lastHelperError = response.errorMessage ?? response.errorCode?.rawValue
            }
        } catch {
            guard generation == controlGeneration else { return }
            // A lost reply does not prove that the helper never took control.
            releaseUnconfirmed = true
            recordXPCFailure(error, now: now)
            lastHelperError = error.description
        }
    }

    private func sendHeartbeatIfDue(now: TimeInterval) async {
        guard let client = commandClient else { return }
        if let last = lastHeartbeatTime, (now - last) < heartbeatIntervalSeconds {
            return
        }
        guard xpcCallsAllowed(now: now) else { return }
        let generation = controlGeneration
        do {
            let response = try await client.heartbeat()
            guard generation == controlGeneration else { return }
            recordXPCReachable()
            lastHelperState = response.state
            if response.ok {
                lastSentTargets = response.appliedTargets
                lastHeartbeatTime = now
                lastHelperError = response.state.lastError
            } else {
                lastSentTargets.removeAll()
                hasActiveHold = false
                lastHelperError = response.errorMessage ?? response.errorCode?.rawValue
            }
        } catch {
            guard generation == controlGeneration else { return }
            recordXPCFailure(error, now: now)
            lastHelperError = error.description
        }
    }

    private func releaseToAutomaticIfNeeded(bypassCircuitBreaker: Bool = false) async {
        speedMismatchSince.removeAll()
        guard !releaseInFlight else { return }
        releaseUnconfirmed = true
        guard let client = commandClient else {
            hasActiveHold = false
            lastSentTargets.removeAll()
            return
        }
        let now = lastTickTime ?? Date().timeIntervalSinceReferenceDate
        if !bypassCircuitBreaker && !xpcCallsAllowed(now: now) {
            // Helper unreachable: its 15s heartbeat watchdog / connection invalidation releases
            // fans to macOS automatic control on its own. Mirror the XPC-failure bookkeeping below.
            hasActiveHold = false
            lastSentTargets.removeAll()
            return
        }
        releaseInFlight = true
        defer { releaseInFlight = false }
        do {
            let response = try await client.restoreAutomatic()
            recordXPCReachable()
            lastHelperState = response.state
            let foreignOwner = response.errorCode == .sessionOwnedByAnotherClient
            hasActiveHold = response.state.hasActiveHold && !foreignOwner
            releaseUnconfirmed = !response.ok && !response.state.releasePending && !foreignOwner
            lastSentTargets.removeAll()
            lastHeartbeatTime = nil
            lastHelperError = response.ok ? nil : (response.errorMessage ?? response.errorCode?.rawValue)
        } catch {
            recordXPCFailure(error, now: now)
            hasActiveHold = false
            lastSentTargets.removeAll()
            lastHelperError = error.description
        }
    }

    // MARK: - XPC Circuit Breaker
    //
    // When the root helper is unreachable (launchd `spawn failed`, stale CDHash, crash), every XPC
    // request blocks until `HelperXPCClient`'s per-request timeout (5s, 25s for target writes).
    // Awaiting those inside `pollOnce` stretched 2s ticks to ~29s and left the UI stale. After a
    // connection-class failure the breaker opens: control ticks skip XPC entirely for a backoff
    // window (10s → 20s → 40s → 60s cap) while sensors keep polling and `lastHelperError` stays set.
    // Once the window elapses a single `getHelperState` probe runs in the background (never
    // awaited by the tick); the breaker closes on the first successful XPC call, on a successful
    // probe, or on a successful `refreshHelperState()`.
    //
    // Safety: the breaker only ever suppresses app → helper traffic. A helper that stops receiving
    // heartbeats releases fans to macOS automatic control after its 15s watchdog, and
    // `RootThermalFloor` runs inside the helper independently of this app.

    /// First backoff window after the helper becomes unreachable.
    public static let xpcInitialBackoffSeconds: Double = 10.0
    /// Upper bound for the exponentially growing backoff window.
    public static let xpcMaxBackoffSeconds: Double = 60.0

    /// Whether XPC writes are currently suspended by the circuit breaker.
    public func isHelperXPCSuspended(now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> Bool {
        guard let until = xpcBackoffUntil else { return false }
        return now < until
    }

    /// Waits for an in-flight background helper probe (tests / diagnostics).
    func waitForHelperProbe() async {
        await helperProbeTask?.value
    }

    static func isConnectionFailure(_ error: HelperXPCError) -> Bool {
        if case .connectionUnavailable = error { return true }
        return false
    }

    static func backoffSeconds(forConsecutiveFailures failures: Int) -> Double {
        let exponent = max(0, min(failures - 1, 16))
        return min(xpcMaxBackoffSeconds, xpcInitialBackoffSeconds * pow(2.0, Double(exponent)))
    }

    /// Returns `true` when a control tick may issue XPC calls. While the breaker is open it returns
    /// `false`; once the backoff window has elapsed it starts (at most one) background probe and
    /// keeps returning `false` until that probe reports the helper reachable again.
    private func xpcCallsAllowed(now: TimeInterval) -> Bool {
        guard let until = xpcBackoffUntil else { return true }
        if now >= until, helperProbeTask == nil, let client = commandClient {
            startHelperProbe(client: client, startedAt: now)
        }
        return false
    }

    private func startHelperProbe(client: any FanCommandClient, startedAt: TimeInterval) {
        let generation = helperProbeGeneration
        helperProbeTask = Task { [weak self] in
            let outcome: Result<HelperStateSnapshot, HelperXPCError>
            do throws(HelperXPCError) {
                outcome = .success(try await client.getHelperState())
            } catch {
                outcome = .failure(error)
            }
            await self?.finishHelperProbe(outcome, generation: generation, startedAt: startedAt)
        }
    }

    private func finishHelperProbe(
        _ outcome: Result<HelperStateSnapshot, HelperXPCError>,
        generation: Int,
        startedAt: TimeInterval
    ) {
        guard generation == helperProbeGeneration else { return }
        helperProbeTask = nil
        switch outcome {
        case .success(let state):
            recordXPCReachable()
            lastHelperState = state
            lastHelperError = state.lastError
        case .failure(let error):
            if Self.isConnectionFailure(error) {
                recordXPCFailure(error, now: startedAt)
            } else {
                recordXPCReachable()
            }
            lastHelperError = error.description
        }
    }

    private func recordXPCFailure(_ error: HelperXPCError, now: TimeInterval) {
        guard Self.isConnectionFailure(error) else { return }
        xpcConsecutiveFailures += 1
        xpcBackoffUntil = now + Self.backoffSeconds(forConsecutiveFailures: xpcConsecutiveFailures)
    }

    /// Closes the breaker after any XPC call that reached the helper.
    private func recordXPCReachable() {
        guard xpcBackoffUntil != nil || xpcConsecutiveFailures > 0 else { return }
        resetXPCCircuitBreaker()
        // The helper may have released our hold (watchdog) or restarted while we were silent:
        // force the next control tick to re-send targets instead of only heartbeating.
        lastSentTargets.removeAll()
        lastHeartbeatTime = nil
    }

    private func resetXPCCircuitBreaker() {
        xpcBackoffUntil = nil
        xpcConsecutiveFailures = 0
        helperProbeGeneration += 1
        helperProbeTask = nil
    }
}
