import Foundation
import HardwareSMC
import HardwareSensors
@testable import MonitorApp
import MonitorAppCore
import Testing

@Suite("MonitorApp session safety")
struct MonitorAppTests {
    @MainActor
    @Test("Lock selects Silent across wake and relaunch without losing manual settings")
    func lockPersistsSilent() async throws {
        let suite = "FanPulse.lock-test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reader = HardwareSensorReader(smc: SMCClient(transport: InMemorySMCTransport()))
        let poller = HardwarePoller(sensorReader: reader)
        let app = MonitorAppState(poller: poller, defaults: defaults)
        app.preferences = MonitorPreferences(profileMode: .manual, manualTargetsRPM: [0: 2300])
        app.handleSessionLock()
        app.handleSessionLock()
        #expect(app.stoppedOnLock)
        #expect(app.preferences.profileMode == .silent)
        await poller.handleSystemWake()
        let relaunched = MonitorAppState(poller: poller, defaults: defaults)
        #expect(relaunched.preferences.profileMode == .silent)
        #expect(relaunched.preferences.manualTargetsRPM[0] == 2300)
    }
}
