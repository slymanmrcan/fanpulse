import Foundation
import HardwareSMC
import HardwareSensors
import HelperXPC
import LoadSampler
import MonitorAppCore
import Observation
import ThermalControlCore

public enum MonitorTab: String, CaseIterable, Identifiable {
    case live
    case curve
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
    public var chartHistory: ChartHistorySnapshot = ChartHistorySnapshot()
    public var preferences: MonitorPreferences {
        didSet {
            savePreferences()
            let current = preferences
            Task { [poller] in
                await poller.updatePreferences(current)
            }
            wakePollingLoop()
        }
    }
    public var daemonStatus: HelperDaemonStatus
    public var daemonMessage: String?
    public var selectedTab: MonitorTab = .live
    public var isPopoverOpen: Bool = false
    public private(set) var isUIVisible: Bool = false

    private let poller: HardwarePoller
    private let daemonService: HelperDaemonService
    private let defaults: UserDefaults
    private var menuBarFormatter = MenuBarFormatter()
    private var pollingTask: Task<Void, Never>?
    private var wakeContinuation: CheckedContinuation<Void, Never>?
    private var onMenuBarTitleChanged: (@MainActor (String) -> Void)?

    public init(
        poller: HardwarePoller,
        daemonService: HelperDaemonService = HelperDaemonService(),
        defaults: UserDefaults = .standard,
        onMenuBarTitleChanged: (@MainActor (String) -> Void)? = nil
    ) {
        self.poller = poller
        self.daemonService = daemonService
        self.defaults = defaults
        self.onMenuBarTitleChanged = onMenuBarTitleChanged
        self.daemonStatus = daemonService.status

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

    public func start() {
        guard pollingTask == nil else { return }
        let initialPrefs = preferences
        pollingTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.poller.updatePreferences(initialPrefs)
            await self.runPollingLoop()
        }
    }

    public func stopAndRestoreAutomatic() async {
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
            wakePollingLoop()
        } else {
            setUIVisible(false)
        }
    }

    public func setUIVisible(_ visible: Bool) {
        guard isUIVisible != visible else { return }
        isUIVisible = visible
        if visible {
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
                            effectivePollIntervalSeconds: snap.effectivePollIntervalSeconds
                        )
                    }
                }
            }
            wakePollingLoop()
        }
    }

    // MARK: - Profile & Helper Actions

    public func selectProfile(_ mode: ProfileMode) {
        preferences.profileMode = mode
    }

    public func setManualTarget(fanIndex: Int, rpm: Double) {
        preferences.manualTargetsRPM[fanIndex] = rpm
        if preferences.profileMode != .manual {
            preferences.profileMode = .manual
        }
    }

    public func registerHelper() {
        do {
            try daemonService.register()
            daemonStatus = daemonService.status
            daemonMessage = daemonStatus == .requiresApproval
                ? strings.helperApprovalNeededMessage
                : strings.helperRegisteredMessage
        } catch {
            daemonStatus = daemonService.status
            daemonMessage = strings.helperRegisterError(error.localizedDescription)
        }
    }

    public func unregisterHelper() {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.daemonService.unregister()
                self.daemonStatus = self.daemonService.status
                self.daemonMessage = self.strings.helperUnregisteredMessage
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
            _ = await self.poller.refreshHelperState()
        }
    }

    // MARK: - Polling Loop

    private func runPollingLoop() async {
        while !Task.isCancelled {
            let interval = await poller.currentEffectivePollInterval()

            if let interval {
                let latest = await poller.pollOnce()
                let history: ChartHistorySnapshot? = isUIVisible
                    ? await poller.chartHistorySnapshot()
                    : nil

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
                // Silent mode + popover closed + no menu bar live metrics: 0% CPU idle pause.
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
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                try? await Task.sleep(for: .seconds(clamped))
            }
            group.addTask { [weak self] in
                await self?.waitUntilWoken()
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func waitUntilWoken() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if let existing = wakeContinuation {
                existing.resume()
            }
            wakeContinuation = continuation
        }
    }

    private func wakePollingLoop() {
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
