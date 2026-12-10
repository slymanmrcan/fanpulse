import Foundation
import HardwareSensors
import HelperXPC
import LoadSampler
import ThermalControlCore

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
    /// Non-nil when the poller could not read any temperature sensor this tick.
    public let sensorWarning: String?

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
    private var hasActiveHold: Bool = false
    private var lastSentTargets: [Int: Double] = [:]
    private var lastHeartbeatTime: TimeInterval?
    private var lastTickTime: TimeInterval?
    private var lastHelperState: HelperStateSnapshot?
    private var lastHelperError: String?
    private var consecutiveEmptyTemperatureTicks: Int = 0
    private var lastRediscoveryTime: TimeInterval?

    public let heartbeatIntervalSeconds: Double

    /// Warning code attached to snapshots / telemetry while no temperature sensor can be read.
    public static let noTemperatureSensorsWarning = "noTemperatureSensors"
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
    }

    public func setPopoverVisible(_ visible: Bool) {
        self.isPopoverVisible = visible
    }

    /// Called on `NSWorkspace.didWakeNotification`: SMC key layout / sensor state may have changed
    /// across sleep, so drop cached discovery and filter history and rescan on the next tick.
    public func handleSystemWake() {
        sensorReader.invalidateDiscovery()
        consecutiveEmptyTemperatureTicks = 0
        lastRediscoveryTime = nil
        lastTickTime = nil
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
        self.preferences = newPreferences

        if previousMode != newPreferences.profileMode || previousCustom != newPreferences.customCurve {
            engine.setProfile(newPreferences.resolvedThermalProfile())
            lastSentTargets.removeAll()
        }

        if newPreferences.profileMode == .silent && hasActiveHold {
            await releaseToAutomaticIfNeeded()
        }
    }

    public func currentEffectivePollInterval() -> Double? {
        let power = powerSourceProvider.currentPowerSource()
        guard let raw = preferences.pollingPolicy.effectiveInterval(
            powerSource: power,
            isAutomaticOnly: preferences.profileMode.isAutomaticOnly,
            isPopoverVisible: isPopoverVisible,
            menuBarOptions: preferences.menuBarDisplay
        ) else {
            return nil
        }
        // When actively controlling fans, never sleep longer than `heartbeatIntervalSeconds` (5s)
        // so the root helper's 15s heartbeat watchdog always has >= 3x safety margin (even on battery).
        if !preferences.profileMode.isAutomaticOnly {
            return min(raw, heartbeatIntervalSeconds)
        }
        return raw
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
        let rawInterval = preferences.pollingPolicy.effectiveInterval(
            powerSource: power,
            isAutomaticOnly: preferences.profileMode.isAutomaticOnly,
            isPopoverVisible: isPopoverVisible,
            menuBarOptions: preferences.menuBarDisplay
        )
        let effectiveInterval: Double? = rawInterval.map {
            preferences.profileMode.isAutomaticOnly ? $0 : min($0, heartbeatIntervalSeconds)
        }

        let dt: Double
        if let prev = lastTickTime {
            dt = max(0.1, min(30.0, now - prev))
        } else {
            dt = effectiveInterval ?? 2.0
        }
        lastTickTime = now

        let useLightweightRead = !preferences.pollingPolicy.shouldPollFullSensorSuite(
            isAutomaticOnly: preferences.profileMode.isAutomaticOnly,
            isPopoverVisible: isPopoverVisible
        )
        let temperatures = readTemperaturesWithRecovery(lightweight: useLightweightRead, now: now)
        let fanSystem = (try? sensorReader.readFanSystem()) ?? FanSystemSnapshot(fans: [], hasFtst: false, ftstValue: nil)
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
        var appliedTargets: [Int: Double] = lastSentTargets

        switch preferences.profileMode {
        case .silent:
            let eval = engine.evaluate(ControlTickInput(readings: temperatures, load: load, fans: fanBounds, dt: dt))
            evaluation = eval
            if hasActiveHold {
                await releaseToAutomaticIfNeeded()
            }
            appliedTargets = [:]

        case .balanced, .aggressiveBuild, .custom:
            let eval = engine.evaluate(ControlTickInput(readings: temperatures, load: load, fans: fanBounds, dt: dt))
            evaluation = eval

            switch eval.action {
            case .releaseToAutomatic:
                await releaseToAutomaticIfNeeded()
                appliedTargets = [:]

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
                appliedTargets = targets
            }

        case .manual:
            let aggregates = SensorAggregator.aggregate(temperatures)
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
                appliedTargets = [:]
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
                appliedTargets = targets
            }
        }

        // Record into fixed-memory RingBuffer history
        let aggregates = evaluation?.aggregates ?? SensorAggregator.aggregate(temperatures)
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

        let snapshot = MonitorSnapshot(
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
            sensorWarning: temperatures.isEmpty ? Self.noTemperatureSensorsWarning : nil
        )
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
            lastHelperState = state
            lastHelperError = state.lastError
            return state
        } catch {
            lastHelperError = error.description
            return nil
        }
    }

    /// Restores macOS automatic fan control and invalidates the XPC connection.
    /// Called from `applicationShouldTerminate` with a 3-second deadline.
    public func gracefulShutdown() async {
        await releaseToAutomaticIfNeeded()
        commandClient?.invalidate()
    }

    // MARK: - Private XPC Coordination

    private func sendTargets(_ targets: [Int: Double], now: TimeInterval) async {
        guard let client = commandClient else {
            lastHelperError = "Privileged helper bağlı değil (salt-okunur mod)"
            return
        }
        do {
            let response = try await client.setFanTargets(targets)
            lastHelperState = response.state
            if response.ok {
                hasActiveHold = true
                lastSentTargets = response.appliedTargets.isEmpty ? targets : response.appliedTargets
                lastHeartbeatTime = now
                lastHelperError = nil
            } else {
                lastHelperError = response.errorMessage ?? response.errorCode?.rawValue
            }
        } catch {
            lastHelperError = error.description
        }
    }

    private func sendHeartbeatIfDue(now: TimeInterval) async {
        guard let client = commandClient else { return }
        if let last = lastHeartbeatTime, (now - last) < heartbeatIntervalSeconds {
            return
        }
        do {
            let response = try await client.heartbeat()
            lastHelperState = response.state
            if response.ok {
                lastHeartbeatTime = now
                lastHelperError = nil
            } else {
                hasActiveHold = response.state.hasActiveHold
                lastHelperError = response.errorMessage ?? response.errorCode?.rawValue
            }
        } catch {
            lastHelperError = error.description
        }
    }

    private func releaseToAutomaticIfNeeded() async {
        guard let client = commandClient else {
            hasActiveHold = false
            lastSentTargets.removeAll()
            return
        }
        do {
            let response = try await client.restoreAutomatic()
            lastHelperState = response.state
            hasActiveHold = response.state.hasActiveHold
            lastSentTargets.removeAll()
            lastHeartbeatTime = nil
            lastHelperError = response.ok ? nil : (response.errorMessage ?? response.errorCode?.rawValue)
        } catch {
            hasActiveHold = false
            lastSentTargets.removeAll()
            lastHelperError = error.description
        }
    }
}
