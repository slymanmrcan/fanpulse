import AppKit
import Darwin
import HardwareSMC
import HardwareSensors
import HelperXPC
import LoadSampler
import MonitorAppCore
import SwiftUI

@MainActor
public final class MonitorAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var appState: MonitorAppState?
    private var smcConnection: SMCConnection?
    private var instanceLockFD: Int32 = -1
    private let hotkeyManager = GlobalHotkeyManager()
    private var wakeObserver: NSObjectProtocol?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        if !acquireSingleInstanceLock() {
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)

        let transport: any SMCTransport
        if let liveConnection = try? SMCConnection(readOnly: true) {
            self.smcConnection = liveConnection
            transport = liveConnection
        } else {
            transport = InMemorySMCTransport()
        }

        let smcClient = SMCClient(transport: transport)
        let sensorReader = HardwareSensorReader(smc: smcClient)
        let loadSampler = SystemLoadSampler()

        let commandClient: (any FanCommandClient)? = Self.makeHelperCommandClient()
        let poller = HardwarePoller(
            sensorReader: sensorReader,
            loadSampler: loadSampler,
            powerSourceProvider: LivePowerSourceProvider(),
            commandClient: commandClient,
            telemetryLogger: TelemetryLogger()
        )

        let state = MonitorAppState(poller: poller)
        // Rescan SMC temperature keys and recheck the console after sleep.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak state] _ in
            Task { @MainActor in
                await poller.handleSystemWake()
                state?.handleSessionActivation()
            }
        }

        state.setMenuBarSnapshotHandler { [weak self] renderData in
            self?.updateStatusItem(with: renderData)
        }
        state.setGlobalHotkeyHandler { [weak self] enabled in
            self?.syncGlobalHotkey(enabled: enabled)
        }
        self.appState = state

        // Suspend immediately on lock. Activation only triggers a fresh console check.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(sessionLocked(_:)),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil,
            suspensionBehavior: .deliverImmediately
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(sessionLocked(_:)),
            name: NSWorkspace.sessionDidResignActiveNotification, object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(sessionActivated(_:)),
            name: Notification.Name("com.apple.screenIsUnlocked"), object: nil,
            suspensionBehavior: .deliverImmediately
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(sessionActivated(_:)),
            name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil
        )

        setupStatusItem()
        setupPopover(state: state)
        syncGlobalHotkey(enabled: state.preferences.globalHotkeyEnabled)
        state.start()
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        hotkeyManager.unregister()
        guard let state = appState else {
            return .terminateNow
        }

        // Graceful shutdown (max 3s deadline): restore macOS automatic fan control before exit.
        Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await state.stopAndRestoreAutomatic()
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(3))
                }
                _ = await group.next()
                group.cancelAll()
            }
            self.smcConnection?.close()
            self.releaseSingleInstanceLock()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc private func sessionLocked(_ notification: Notification) {
        appState?.handleSessionLock()
    }

    @objc private func sessionActivated(_ notification: Notification) {
        appState?.handleSessionActivation()
    }

    // MARK: - Single-Instance Guard

    /// Ensures only one `FanPulse` instance can run at a time (both `.app` bundle and bare CLI launches).
    private func acquireSingleInstanceLock() -> Bool {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? HelperXPCConstants.defaultAppBundleIdentifier
        let others = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }
        if let existing = others.first {
            existing.activate()
            return false
        }

        let lockPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("\(bundleID).lock")
        let fd = open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            return true
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        instanceLockFD = fd
        return true
    }

    private func releaseSingleInstanceLock() {
        if instanceLockFD >= 0 {
            flock(instanceLockFD, LOCK_UN)
            close(instanceLockFD)
            instanceLockFD = -1
        }
    }

    // MARK: - Status Item & Popover

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "fan.fill", accessibilityDescription: "FanPulse")
            button.imagePosition = .imageOnly
            button.title = ""
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.action = #selector(handleStatusItemClick(_:))
            button.target = self
        }
        self.statusItem = item
    }

    private func syncGlobalHotkey(enabled: Bool) {
        hotkeyManager.setEnabled(enabled) { [weak self] in
            self?.appState?.toggleQuickProfile()
        }
    }

    private var lastRenderedData: MenuBarRenderData?

    private func updateStatusItem(with data: MenuBarRenderData) {
        guard let button = statusItem?.button else { return }
        guard data != lastRenderedData else { return }
        lastRenderedData = data

        button.title = ""
        button.imagePosition = .imageOnly
        button.image = MenuBarStatusRenderer.renderImage(for: data)
    }

    private func setupPopover(state: MonitorAppState) {
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = NSHostingController(
            rootView: PopoverRootView(state: state) {
                NSApp.terminate(nil)
            }
        )
    }

    @objc private func handleStatusItemClick(_ sender: AnyObject?) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)

        if isRightClick {
            if popover.isShown {
                popover.performClose(sender)
            }
            showQuickContextMenu()
        } else {
            togglePopover(sender)
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            appState?.setPopoverOpen(true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func showQuickContextMenu() {
        guard let item = statusItem, let state = appState else { return }
        state.refreshLaunchAtLoginStatus()

        let s = state.strings
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Live telemetry header
        let tempStr = state.snapshot?.primaryDieCelsius.map { String(format: "%.1f°C", $0) } ?? "--.-°C"
        let headerTitle: String
        if state.hasHardwareFans {
            let rpmStr = state.snapshot?.primaryFanRPM.map { "\(Int($0.rounded())) RPM" } ?? "-- RPM"
            headerTitle = "FanPulse · \(tempStr) · \(rpmStr)"
        } else {
            headerTitle = "FanPulse · \(tempStr) · \(s.monitorOnlyBadge)"
        }
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        // Quick profile switcher (only on Macs with hardware fans)
        if state.hasHardwareFans {
            let profileHeader = NSMenuItem(title: s.quickMenuProfileHeader, action: nil, keyEquivalent: "")
            profileHeader.isEnabled = false
            menu.addItem(profileHeader)

            for mode in ProfileMode.allCases {
                let profileItem = NSMenuItem(
                    title: mode.displayName,
                    action: #selector(selectProfileFromMenu(_:)),
                    keyEquivalent: ""
                )
                profileItem.target = self
                profileItem.representedObject = mode.rawValue
                profileItem.state = (state.preferences.profileMode == mode) ? .on : .off
                menu.addItem(profileItem)
            }

            menu.addItem(.separator())

            let toggleItem = NSMenuItem(
                title: s.quickMenuToggleBuild,
                action: #selector(toggleQuickProfileFromMenu(_:)),
                keyEquivalent: ""
            )
            toggleItem.target = self
            menu.addItem(toggleItem)
            menu.addItem(.separator())
        }

        // Launch at Login toggle
        let loginItem = NSMenuItem(
            title: s.launchAtLoginToggle,
            action: #selector(toggleLaunchAtLoginFromMenu(_:)),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = state.launchAtLoginStatus.isEnabled ? .on : .off
        loginItem.isEnabled = (state.launchAtLoginStatus != .outsideAppBundle)
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let openItem = NSMenuItem(
            title: s.quickMenuOpenPopover,
            action: #selector(togglePopover(_:)),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let quitTitle = state.hasHardwareFans ? s.quitReturnAuto : s.quitSimple
        let quitItem = NSMenuItem(
            title: quitTitle,
            action: #selector(quitFromMenu(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func selectProfileFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ProfileMode(rawValue: raw) else {
            return
        }
        appState?.selectProfile(mode)
    }

    @objc private func toggleQuickProfileFromMenu(_ sender: NSMenuItem) {
        appState?.toggleQuickProfile()
    }

    @objc private func toggleLaunchAtLoginFromMenu(_ sender: NSMenuItem) {
        guard let state = appState else { return }
        state.setLaunchAtLogin(!state.launchAtLoginStatus.isEnabled)
    }

    @objc private func quitFromMenu(_ sender: NSMenuItem) {
        NSApp.terminate(nil)
    }

    public func popoverDidClose(_ notification: Notification) {
        appState?.setPopoverOpen(false)
    }

    private static func makeHelperCommandClient() -> (any FanCommandClient)? {
        // Only connect when a valid Developer ID Team ID or ad-hoc cdhash is configured
        // via embedded Info.plist (MonitorApp.app bundle) or environment variables.
        let info = Bundle.main.infoDictionary ?? [:]
        let env = ProcessInfo.processInfo.environment

        let teamID = (info["FanPulseTeamID"] as? String)
            ?? env["FANPULSE_TEAM_ID"]
        let helperCDHash = (info["FanPulseHelperCDHash"] as? String)
            ?? env["FANPULSE_HELPER_CDHASH"]

        let policy: CodeSigningPolicy?
        if let teamID, !teamID.isEmpty {
            policy = .developerID(
                bundleIdentifier: HelperXPCConstants.defaultHelperBundleIdentifier,
                teamID: teamID
            )
        } else if let helperCDHash, !helperCDHash.isEmpty {
            policy = .adHocPinned(
                bundleIdentifier: HelperXPCConstants.defaultHelperBundleIdentifier,
                cdhashHex: helperCDHash
            )
        } else {
            policy = nil
        }

        guard let policy,
              let xpcClient = try? HelperXPCClient(signingPolicy: policy)
        else {
            return nil
        }
        return LiveFanCommandClient(client: xpcClient)
    }
}
