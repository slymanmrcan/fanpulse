import Foundation
import HardwareSMC
import HardwareSensors
@testable import MonitorAppCore
import Testing

@Suite("Local process analysis")
struct ProcessActivityTests {
    typealias Counter = ProcessActivity.Counter

    @Test("The process list includes this process and excludes system launchd for a normal user")
    func userOnlyProcesses() {
        let ids = ProcessActivity.currentUserPIDs()
        #expect(ids.contains(getpid()))
        #expect(ProcessActivity.belongsToCurrentUser(getpid()))
        #expect(!ProcessActivity.belongsToCurrentUser(-1))
        if getuid() != 0 {
            #expect(!ids.contains(1))
            #expect(!ProcessActivity.belongsToCurrentUser(1))
        }
    }

    @Test("Only executable basenames and outer bundle names enter the list")
    func labels() {
        #expect(ProcessActivity.label(for: "/Applications/Browser.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper") == "Browser")
        #expect(ProcessActivity.label(for: "/usr/local/bin/node") == "node")
        #expect(ProcessActivity.label(for: "mcp --header secret") == nil)
        #expect(ProcessActivity.label(for: "/bin/mcp --token=private") == nil)
        #expect(ProcessActivity.label(for: "/tmp/line\nbreak") == nil)
    }

    @Test("CPU is normalized to all cores and the busiest PID represents each app")
    func aggregate() throws {
        var activity = ProcessActivity()
        let base: [Int32: Counter] = [
            1: Counter(name: "Editor", start: 10, ticks: 20, bytes: 200),
            2: Counter(name: "Editor", start: 20, ticks: 40, bytes: 100),
            3: Counter(name: "Gone", start: 30, ticks: 5, bytes: 250)
        ]
        #expect(activity.rank(base, now: 100, cores: 4).isEmpty)
        let rows = activity.rank([
            1: Counter(name: "Editor", start: 10, ticks: 30, bytes: 100),
            2: Counter(name: "Editor", start: 20, ticks: 110, bytes: 200),
            3: Counter(name: "New", start: 150, ticks: 20, bytes: 1),
            4: Counter(name: "Old", start: 10, ticks: 5000, bytes: 50)
        ], now: 200, cores: 4)
        #expect(rows == [AppLoad(name: "Editor", pid: 2, cpu: 20, bytes: 300),
                         AppLoad(name: "New", pid: 3, cpu: 5, bytes: 1)])
    }

    @Test("Only the top five groups appear, ordered by CPU")
    func ranking() {
        var activity = ProcessActivity()
        _ = activity.rank([:], now: 10, cores: 1)
        var counters: [Int32: Counter] = [:]
        for i in 1...8 {
            counters[Int32(i)] = Counter(name: "app\(i)", start: 12, ticks: UInt64(i), bytes: 100)
        }
        let rows = activity.rank(counters, now: 110, cores: 1)
        #expect(rows.map(\.name) == ["app8", "app7", "app6", "app5", "app4"])
    }

    @Test("One continuous hot interval captures its peak and matching CPU list")
    func peak() {
        var activity = ProcessActivity()
        let date = Date()
        let loads = [AppLoad(name: "Browser", pid: 9, cpu: 6, bytes: 1)]
        activity.observe([(date, 79.9)], loads: loads)
        #expect(activity.events.isEmpty)
        activity.observe([(date, 80)], loads: [])
        #expect(activity.events.count == 1)
        activity.observe([(date.addingTimeInterval(5), 84)], loads: loads)
        activity.observe([], loads: [])
        activity.observe([(date.addingTimeInterval(10), 81)], loads: [])
        #expect(activity.events == [TemperatureEvent(date: date.addingTimeInterval(5), celsius: 84, loads: loads)])
    }

    @Test("History persists only the last 20 peaks with no PID, memory or paths")
    func boundedLocalHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("peaks.json")
        var monitor = ProcessActivity(file: file)
        let rows = (1...7).map { AppLoad(name: "App\($0)", pid: 99, cpu: 3, bytes: 789) }
        for i in 0..<25 {
            monitor.observe([(Date(), 65)], loads: rows)
            monitor.observe([(Date(timeIntervalSince1970: Double(i)), 80)], loads: rows)
        }
        #expect(!monitor.saveFailed)
        let restored = ProcessActivity(file: file)
        #expect(restored.events.count == 20)
        #expect(restored.events.first?.date.timeIntervalSince1970 == 24)
        #expect(restored.events.last?.date.timeIntervalSince1970 == 5)
        #expect(restored.events.allSatisfy { $0.apps.count == 5 })
        let data = try Data(contentsOf: file)
        let records = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        for record in records {
            #expect(Set(record.keys) == ["date", "celsius", "apps"])
            let apps = try #require(record["apps"] as? [[String: Any]])
            #expect(apps.allSatisfy { Set($0.keys) == ["name", "cpu"] })
        }
    }

    @Test("A dip below 80 separates peaks even inside the same CPU window",
          arguments: [true, false])
    func separatedPeaks(splitWindow: Bool) async {
        let transport = InMemorySMCTransport()
        let poller = HardwarePoller(sensorReader: HardwareSensorReader(smc: SMCClient(transport: transport)))
        var activity = ProcessActivity()
        let first = [AppLoad(name: "First", pid: 7, cpu: 10, bytes: 0)]
        let second = [AppLoad(name: "Second", pid: 8, cpu: 15, bytes: 0)]
        for (index, temp) in [86.0, 72, 83, 82].enumerated() {
            transport.setDouble(key: "Tp01", type: .flt, value: temp)
            _ = await poller.pollOnce(now: 10 + Double(index))
            if splitWindow && index == 1 {
                activity.observe(await poller.takeProcessSamples(), loads: first)
            }
        }
        activity.observe(await poller.takeProcessSamples(), loads: second)
        #expect(activity.events.map { $0.celsius } == [83, 86])
        #expect(activity.events.first?.apps.first?.name == "Second")
        #expect(activity.events.last?.apps.first?.name == (splitWindow ? "First" : "Second"))
    }

    @Test("A short temperature peak survives until the process window closes")
    func shortPeak() async {
        let transport = InMemorySMCTransport()
        transport.setDouble(key: "Tp01", type: .flt, value: 82)
        let poller = HardwarePoller(sensorReader: HardwareSensorReader(smc: SMCClient(transport: transport)))
        _ = await poller.pollOnce(now: 10)
        transport.setDouble(key: "Tp01", type: .flt, value: 52)
        _ = await poller.pollOnce(now: 12)
        let samples = await poller.takeProcessSamples()
        #expect(samples.first?.0 == Date(timeIntervalSinceReferenceDate: 10))
        #expect(samples.map { $0.1 } == [82, 52])
        #expect(await poller.takeProcessSamples().first?.1 == 52)
        #expect(transport.writeLog.isEmpty)
    }
}
