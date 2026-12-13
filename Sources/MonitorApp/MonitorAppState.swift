import CoreGraphics
import Foundation
import HardwareSMC
import HardwareSensors
import HelperXPC
import LoadSampler
import MonitorAppCore
import Observation
import ServiceManagement
import ThermalControlCore

public enum MonitorTab: String, CaseIterable, Identifiable {
    case live
    case curve
    case processes
    case settings

    public var id: String { rawValue }
}

/// MainActor observable state driving `MonitorApp` SwiftUI views.
/// Enforces occlusion isolation: when `isUIVisible == false`, SwiftUI-observed
/// chart & sensor properties are NOT mutated (zero UI redraw while popover is hidden).
@MainActor
@Observable
public final class MonitorAppState {
    private static let prefsKey = "com.fanpulse.app.preferences.v1"
    private static let langKey = "com.fanpulse.app.language.v1"

    public var language: AppLanguage {
        didSet {
            defaults.set(language.rawValue, forKey: Self.langKey)
        }
    }

    public var strings: AppStrings {
        AppStrings(language)
    }

    public var snapshot: MonitorSnapshot?
    private(set) var stoppedOnLock = false
    private(set) var speedFault: FanSpeedFault?
    public var chartHistory: ChartHistorySnapshot = ChartHistorySnapshot()
    var processLoads: [AppLoad] = []
    var temperatureEvents: [TemperatureEvent] = []
    var processSaveFailed = false
    var processSampleReady = false
    @ObservationIgnored private var processTask: Task<Void, Never>?
    @ObservationIgnored private var pendingProcesses: (loads: [AppLoad]?, events: [TemperatureEvent], saveFailed: Bool)?
    public var preferences: MonitorPreferences {
        didSet {
            savePreferences()
            if preferences.globalHotkeyEnabled != oldValue.globalHotkeyEnabled {
                onGlobalHotkeyEnabledChanged?(preferences.globalHotkeyEnabled)
            }
            scheduleControlUpdate()
        }
    }

    // A locked or inactive session suspends control without changing the saved selection.
    var effectivePreferences: MonitorPreferences {
        var current = preferences
        if stoppedOnLock || current.automaticOnly {
            current.profileMode = .silent
            current.automaticOnly = true
        }
        return current
    }

    private func scheduleControlUpdate() {
        let current = effectivePreferences
        Task { [weak self, poller] in
            guard self?.effectivePreferences == current else { return }
            await poller.updatePreferences(current)
            self?.wakePollingLoop()
        }
    }

    public var daemonStatus: HelperDaemonStatus
    public var daemonMessage: String?
    public var launchAtLoginStatus: LaunchAtLoginStatus
    public var launchAtLoginMessage: String?
    public var selectedTab: MonitorTab = .live
    public var isPopoverOpen: Bool = false
    public private(set) var isUIVisible: Bool = false

    /// `false` once a hardware snapshot confirms the Mac has zero fans (e.g. MacBook Air).
    public var hasHardwareFans: Bool {
        guard let snapshot else { return true }
        return !snapshot.fanSystem.fans.isEmpty
    }

    private let poller: HardwarePoller
    private let daemonService: HelperDaemonService
    private let launchAtLoginService: LaunchAtLoginService
    private let defaults: UserDefaults
    private var menuBarFormatter = MenuBarFormatter()
    private var pollingTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var wakeContinuation: CheckedContinuation<Void, Never>?
    private var onMenuBarTitleChanged: (@MainActor (String) -> Void)?
    private var onMenuBarSnapshotChanged: (@MainActor (MenuBarRenderData) -> Void)?
    private var onGlobalHotkeyEnabledChanged: (@MainActor (Bool) -> Void)?
    private var didAttemptAutoReconcileHelper: Bool = false
    private var isReconcilingHelper: Bool = false

    public init(
        poller: HardwarePoller,
        daemonService: HelperDaemonService = HelperDaemonService(),
        launchAtLoginService: LaunchAtLoginService = LaunchAtLoginService(),
        defaults: UserDefaults = .standard,
        onMenuBarTitleChanged: (@MainActor (String) -> Void)? = nil
    ) {
        self.poller = poller
        self.daemonService = daemonService
        self.launchAtLoginService = launchAtLoginService
        self.defaults = defaults
        self.onMenuBarTitleChanged = onMenuBarTitleChanged
        self.daemonStatus = daemonService.status
        self.launchAtLoginStatus = launchAtLoginService.status

        if let rawLang = defaults.string(forKey: Self.langKey),
           let savedLang = AppLanguage(rawValue: rawLang) {
            self.language = savedLang
        } else {
            self.language = .system
        }

        if let data = defaults.data(forKey: Self.prefsKey),
           let decoded = try? JSONDecoder().decode(MonitorPreferences.self, from: data) {
            self.preferences = decoded
        } else {
            self.preferences = MonitorPreferences()
        }
    }

    public func setMenuBarTitleHandler(_ handler: @escaping @MainActor (String) -> Void) {
        self.onMenuBarTitleChanged = handler
    }

    public func setMenuBarSnapshotHandler(_ handler: @escaping @MainActor (MenuBarRenderData) -> Void) {
        self.onMenuBarSnapshotChanged = handler
    }

    public func setGlobalHotkeyHandler(_ handler: @escaping @MainActor (Bool) -> Void) {
        self.onGlobalHotkeyEnabledChanged = handler
    }

    public func start() {
        guard pollingTask == nil else { return }
        // Process enumeration and file writes stay off both the UI and fan-control loop.
        processTask = Task.detached(priority: .utility) { [weak self, poller] in
            let file = TelemetryLogger.defaultLogFileURL.deletingLastPathComponent()
                .appendingPathComponent("Activity/peaks.json")
            var activity = ProcessActivity(file: file)
            _ = activity.sample()
            await self?.publishProcesses(nil, events: activity.events, saveFailed: false)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                let loads = activity.sample()
                let samples = await poller.takeProcessSamples()
                activity.observe(samples, loads: loads)
                await self?.publishProcesses(loads, events: activity.events, saveFailed: activity.saveFailed)
            }
        }
        pollingTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            self.checkConsoleSession()
            await self.poller.updatePreferences(self.effectivePreferences)
            // Proactively verify helper XPC connectivity on launch and self-heal stale registrations.
            if self.daemonService.status == .enabled {
                let state = await self.poller.refreshHelperState()
                let err = await self.poller.currentHelperError()
                if state == nil, err != nil {
                    await self.autoReconcileHelperIfNeeded()
                }
            }
            await self.runPollingLoop()
        }
    }

    private func publishProcesses(_ loads: [AppLoad]?, events: [TemperatureEvent], saveFailed: Bool) {
        guard isUIVisible else {
            pendingProcesses = (loads, events, saveFailed)
            return
        }
        if let loads {
            processLoads = loads
            processSampleReady = true
        }
        if temperatureEvents != events { temperatureEvents = events }
        processSaveFailed = saveFailed
    }

    public func stopAndRestoreAutomatic() async {
        processTask?.cancel()
        processTask = nil
        pollingTask?.cancel()
        pollingTask = nil
        wakePollingLoop()
        await poller.gracefulShutdown()
    }

    public func setPopoverOpen(_ open: Bool) {
        isPopoverOpen = open
        Task { [poller] in
            await poller.setPopoverVisible(open)
        }
        if open {
            daemonStatus = daemonService.status
            launchAtLoginStatus = launchAtLoginService.status
            wakePollingLoop()
        } else {
            setUIVisible(false)
        }
    }

    public func setUIVisible(_ visible: Bool) {
        guard isUIVisible != visible else { return }
        isUIVisible = visible
        if visible {
            if let pendingProcesses {
                publishProcesses(pendingProcesses.loads, events: pendingProcesses.events, saveFailed: pendingProcesses.saveFailed)
                self.pendingProcesses = nil
            }
            Task { [weak self] in
                guard let self else { return }
                let history = await self.poller.chartHistorySnapshot()
                let helperState = await self.poller.refreshHelperState()
                if self.isUIVisible {
                    self.chartHistory = history
                    if let snap = self.snapshot, let helperState {
                        self.snapshot = MonitorSnapshot(
                            timestamp: snap.timestamp,
                            temperatures: snap.temperatures,
                            fanSystem: snap.fanSystem,
                            load: snap.load,
                            powerSource: snap.powerSource,
                            profileMode: snap.profileMode,
                            evaluation: snap.evaluation,
                            appliedTargetsRPM: snap.appliedTargetsRPM,
                            helperState: helperState,
                            helperError: snap.helperError,
                            effectivePollIntervalSeconds: snap.effectivePollIntervalSeconds,
                            sensorWarning: snap.sensorWarning
                        )
                    }
                }
            }
            wakePollingLoop()
        }
    }

    // MARK: - Profile & Helper Actions

    // Also check on launch and while controlling fans, in case a lock notification
    // was missed. The lock key is absent in a normal unlocked console session.
    private var canControlFans: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey] as? Bool == true
            && session[kCGSessionLoginDoneKey] as? Bool == true
            && session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    @discardableResult
    private func checkConsoleSession() -> Bool {
        return updateConsoleAvailability(canControlFans)
    }

    func updateConsoleAvailability(_ available: Bool) -> Bool {
        let shouldPause = !available && !preferences.automaticOnly
        guard stoppedOnLock != shouldPause else { return false }
        stoppedOnLock = shouldPause
        return true
    }

    func handleSessionLock() {
        if updateConsoleAvailability(false) { scheduleControlUpdate() }
    }

    func handleSessionActivation() {
        // A notification only wakes the loop. The console check authorizes resuming.
        wakePollingLoop()
    }

    public func selectProfile(_ mode: ProfileMode) {
        guard hasHardwareFans || mode == .silent else { return }
        guard canControlFans else {
            handleSessionLock()
            return
        }
        stoppedOnLock = false
        speedFault = nil
        var selected = preferences
        selected.automaticOnly = false
        selected.profileMode = mode
        preferences = selected
    }

    /// Toggles between the Silent and Aggressive / Build curves.
    public func toggleQuickProfile() {
        guard hasHardwareFans else { return }
        selectProfile(preferences.profileMode == .silent ? .aggressiveBuild : .silent)
    }

    public func refreshLaunchAtLoginStatus() {
        launchAtLoginStatus = launchAtLoginService.status
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        guard launchAtLoginService.isRunningInsideAppBundle else {
            launchAtLoginStatus = .outsideAppBundle
            launchAtLoginMessage = strings.launchAtLoginOutsideBundle
            return
        }
        do {
            try launchAtLoginService.setEnabled(enabled)
            launchAtLoginStatus = launchAtLoginService.status
            if launchAtLoginStatus == .requiresApproval {
                launchAtLoginMessage = strings.launchAtLoginNeedsApproval
                SMAppService.openSystemSettingsLoginItems()
            } else {
                launchAtLoginMessage = nil
            }
        } catch {
            launchAtLoginStatus = launchAtLoginService.status
            if launchAtLoginStatus == .requiresApproval {
                launchAtLoginMessage = strings.launchAtLoginNeedsApproval
                SMAppService.openSystemSettingsLoginItems()
            } else {
                launchAtLoginMessage = strings.launchAtLoginError(error.localizedDescription)
            }
        }
    }

    public func setManualTarget(fanIndex: Int, rpm: Double) {
        guard preferences.profileMode == .manual else { return }
        preferences.manualTargetsRPM[fanIndex] = rpm
    }

    public func registerHelper() {
        do {
            try daemonService.register()
            daemonStatus = daemonService.status
            if daemonStatus == .requiresApproval {
                daemonMessage = strings.helperApprovalNeededMessage
                SMAppService.openSystemSettingsLoginItems()
            } else {
                daemonMessage = strings.helperRegisteredMessage
            }
            refreshHelperStatus()
        } catch {
            daemonStatus = daemonService.status
            if daemonStatus == .requiresApproval {
                daemonMessage = strings.helperApprovalNeededMessage
                SMAppService.openSystemSettingsLoginItems()
                refreshHelperStatus()
            } else {
                daemonMessage = strings.helperRegisterError(error.localizedDescription)
            }
        }
    }

    public func unregisterHelper() {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.daemonService.unregister()
                self.daemonStatus = self.daemonService.status
                self.daemonMessage = self.strings.helperUnregisteredMessage
                self.refreshHelperStatus()
            } catch {
                self.daemonStatus = self.daemonService.status
                self.daemonMessage = self.strings.helperUnregisterError(error.localizedDescription)
            }
        }
    }

    public func refreshHelperStatus() {
        daemonStatus = daemonService.status
        Task { [weak self] in
            guard let self else { return }
            let helperState = await self.poller.refreshHelperState()
            let helperError = await self.poller.currentHelperError()
            if let snap = self.snapshot {
                self.snapshot = MonitorSnapshot(
                    timestamp: snap.timestamp,
                    temperatures: snap.temperatures,
                    fanSystem: snap.fanSystem,
                    load: snap.load,
                    powerSource: snap.powerSource,
                    profileMode: snap.profileMode,
                    evaluation: snap.evaluation,
                    appliedTargetsRPM: snap.appliedTargetsRPM,
                    helperState: helperState,
                    helperError: helperError,
                    effectivePollIntervalSeconds: snap.effectivePollIntervalSeconds,
                    sensorWarning: snap.sensorWarning
                )
            }
            if helperError == nil {
                self.daemonMessage = nil
            }
            self.wakePollingLoop()
        }
    }

    /// Automatically unregisters and re-registers `SMAppService.daemon` once per launch
    /// when the daemon is reported `.enabled` but XPC fails (e.g. after an ad-hoc rebuild changes CDHash).
    private func autoReconcileHelperIfNeeded() async {
        guard !didAttemptAutoReconcileHelper, !isReconcilingHelper else { return }
        guard daemonService.status == .enabled else { return }
        didAttemptAutoReconcileHelper = true
        isReconcilingHelper = true
        defer { isReconcilingHelper = false }

        do {
            try await daemonService.unregister()
            // Give launchd / smd a brief settle window to tear down the previous daemon before re-registering.
            _ = try? await Task.sleep(for: .milliseconds(500))

            var registered = false
            for attempt in 0..<3 {
                do {
                    try daemonService.register()
                    registered = true
                    break
                } catch {
                    if attempt < 2 {
                        _ = try? await Task.sleep(for: .milliseconds(700))
                    } else {
                        throw error
                    }
                }
            }

            daemonStatus = daemonService.status
            if registered {
                _ = try? await Task.sleep(for: .milliseconds(300))
            }
            let helperState = await poller.refreshHelperState()
            let helperError = await poller.currentHelperError()
            if helperState != nil && helperError == nil {
                daemonMessage = nil
            }
            if let snap = self.snapshot {
                self.snapshot = MonitorSnapshot(
                    timestamp: snap.timestamp,
                    temperatures: snap.temperatures,
                    fanSystem: snap.fanSystem,
                    load: snap.load,
                    powerSource: snap.powerSource,
                    profileMode: snap.profileMode,
                    evaluation: snap.evaluation,
                    appliedTargetsRPM: snap.appliedTargetsRPM,
                    helperState: helperState,
                    helperError: helperError,
                    effectivePollIntervalSeconds: snap.effectivePollIntervalSeconds,
                    sensorWarning: snap.sensorWarning
                )
            }
        } catch {
            daemonStatus = daemonService.status
        }
    }

    // MARK: - Polling Loop

    private func runPollingLoop() async {
        while !Task.isCancelled {
            if checkConsoleSession() {
                await poller.updatePreferences(effectivePreferences)
            }
            let interval = await poller.currentEffectivePollInterval()

            if let interval {
                let latest = await poller.pollOnce()
                // Persist the safety stop even when the popover is closed.
                if let fault = latest.fanSpeedFault {
                    speedFault = fault
                    stoppedOnLock = false
                    var stopped = preferences
                    stopped.profileMode = .silent
                    stopped.automaticOnly = true
                    preferences = stopped
                }
                let history: ChartHistorySnapshot? = isUIVisible
                    ? await poller.chartHistorySnapshot()
                    : nil

                // Self-heal stale helper registration if XPC rejected due to signature/CDHash drift.
                if latest.helperState == nil,
                   let err = latest.helperError,
                   err.localizedCaseInsensitiveContains("unavailable") || err.localizedCaseInsensitiveContains("iletişim") {
                    await autoReconcileHelperIfNeeded()
                }

                let primaryFan = latest.fanSystem.fans.first
                onMenuBarSnapshotChanged?(
                    MenuBarRenderData(
                        primaryCelsius: latest.primaryDieCelsius,
                        cpuLoadPercent: latest.load.cpuPercent,
                        gpuLoadPercent: latest.load.gpuPercent,
                        fanRPM: primaryFan?.actualRPM,
                        fanMinRPM: primaryFan?.minRPM ?? 1000.0,
                        fanMaxRPM: primaryFan?.maxRPM ?? 4900.0,
                        options: preferences.menuBarDisplay,
                        hasFanFault: speedFault != nil || latest.thermalWarning || latest.silentHandoffWarning
                    )
                )

                // Always update menu bar title ONLY if the formatted string changed.
                if let changedTitle = menuBarFormatter.nextTitleIfChanged(
                    primaryCelsius: latest.primaryDieCelsius,
                    cpuLoadPercent: latest.load.cpuPercent,
                    gpuLoadPercent: latest.load.gpuPercent,
                    primaryFanRPM: latest.primaryFanRPM,
                    options: preferences.menuBarDisplay
                ) {
                    onMenuBarTitleChanged?(changedTitle)
                }

                // Occlusion gate: only touch SwiftUI-observed properties while UI is visible.
                if isUIVisible {
                    self.snapshot = latest
                    if let history {
                        self.chartHistory = history
                    }
                }

                await sleepOrWake(seconds: interval)
            } else {
                // Pause the main loop. The independent process sampler stays active.
                onMenuBarSnapshotChanged?(
                    MenuBarRenderData(
                        primaryCelsius: nil,
                        cpuLoadPercent: nil,
                        gpuLoadPercent: nil,
                        fanRPM: nil,
                        fanMinRPM: 1000.0,
                        fanMaxRPM: 4900.0,
                        options: preferences.menuBarDisplay,
                        hasFanFault: speedFault != nil
                    )
                )
                if let cleared = menuBarFormatter.nextTitleIfChanged(
                    primaryCelsius: nil,
                    cpuLoadPercent: nil,
                    gpuLoadPercent: nil,
                    primaryFanRPM: nil,
                    options: preferences.menuBarDisplay
                ) {
                    onMenuBarTitleChanged?(cleared)
                }
                await waitUntilWoken()
            }
        }
    }

    private func sleepOrWake(seconds: Double) async {
        let clamped = max(0.25, seconds)
        let task = Task<Void, Never> {
            _ = try? await Task.sleep(for: .seconds(clamped))
        }
        sleepTask = task
        await task.value
        if sleepTask == task {
            sleepTask = nil
        }
    }

    private func waitUntilWoken() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if let existing = wakeContinuation {
                    existing.resume()
                }
                wakeContinuation = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.wakePollingLoop()
            }
        }
    }

    private func wakePollingLoop() {
        sleepTask?.cancel()
        sleepTask = nil
        if let cont = wakeContinuation {
            wakeContinuation = nil
            cont.resume()
        }
    }

    private func savePreferences() {
        if let data = try? JSONEncoder().encode(preferences) {
            defaults.set(data, forKey: Self.prefsKey)
        }
    }
}
