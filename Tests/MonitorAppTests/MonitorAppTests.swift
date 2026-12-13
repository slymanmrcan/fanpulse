import Foundation
import HardwareSMC
import HardwareSensors
@testable import MonitorApp
import MonitorAppCore
import Testing

@Suite("MonitorApp session safety")
struct MonitorAppTests {
    @MainActor
    @Test("Lock and wake temporarily suspend control while relaunch preserves the selected profile",
          arguments: ProfileMode.allCases)
    func lockPreservesSelection(mode: ProfileMode) async throws {
        let suite = "FanPulse.lock-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reader = HardwareSensorReader(smc: SMCClient(transport: InMemorySMCTransport()))
        let poller = HardwarePoller(sensorReader: reader)
        let app = MonitorAppState(poller: poller, defaults: defaults)
        app.preferences = MonitorPreferences(profileMode: mode, manualTargetsRPM: [0: 2300])
        app.handleSessionLock()
        app.handleSessionLock()
        #expect(app.stoppedOnLock)
        #expect(app.effectivePreferences.automaticOnly)
        #expect(!app.preferences.automaticOnly)
        #expect(app.preferences.profileMode == mode)
        #expect(app.effectivePreferences.profileMode == .silent)
        app.preferences.menuBarDisplay.showCPULoad = true
        await poller.handleSystemWake()
        app.handleSessionActivation()
        #expect(app.effectivePreferences.profileMode == .silent)
        #expect(!app.updateConsoleAvailability(false))
        let relaunched = MonitorAppState(poller: poller, defaults: defaults)
        #expect(relaunched.preferences.profileMode == mode)
        #expect(!relaunched.preferences.automaticOnly)
        #expect(relaunched.preferences.menuBarDisplay.showCPULoad)
        #expect(relaunched.preferences.manualTargetsRPM[0] == 2300)
        _ = relaunched.updateConsoleAvailability(false)
        #expect(relaunched.effectivePreferences.profileMode == .silent)
        #expect(relaunched.effectivePreferences.automaticOnly)
        _ = relaunched.updateConsoleAvailability(true)
        #expect(relaunched.effectivePreferences.profileMode == mode)
        #expect(!relaunched.effectivePreferences.automaticOnly)
        #expect(!relaunched.stoppedOnLock)
        #expect(!relaunched.updateConsoleAvailability(true))
    }

    @MainActor
    @Test("An explicit Silent selection replaces a suspended Build profile")
    func explicitSilentIsRemembered() throws {
        let suite = "FanPulse.profile-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reader = HardwareSensorReader(smc: SMCClient(transport: InMemorySMCTransport()))
        let poller = HardwarePoller(sensorReader: reader)
        let app = MonitorAppState(poller: poller, defaults: defaults)
        app.preferences.profileMode = .aggressiveBuild
        app.handleSessionLock()
        _ = app.updateConsoleAvailability(true)
        app.preferences.profileMode = .silent
        #expect(!app.updateConsoleAvailability(true))
        #expect(app.effectivePreferences.profileMode == .silent)
        #expect(MonitorAppState(poller: poller, defaults: defaults).preferences.profileMode == .silent)
    }
}
