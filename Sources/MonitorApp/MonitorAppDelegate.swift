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
            commandClient: commandClient
        )

        let state = MonitorAppState(poller: poller)
        state.setMenuBarSnapshotHandler { [weak self] renderData in
            self?.updateStatusItem(with: renderData)
        }
        self.appState = state

        setupStatusItem()
        setupPopover(state: state)
        state.start()
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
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
            button.action = #selector(togglePopover(_:))
            button.target = self
        }
        self.statusItem = item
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
