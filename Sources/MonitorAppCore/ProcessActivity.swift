import Darwin
import Foundation

package struct AppLoad: Sendable, Equatable {
    package let name: String
    package var pid: Int32
    package var cpu: Double
    package var bytes: UInt64

    package init(name: String, pid: Int32, cpu: Double, bytes: UInt64) {
        self.name = name
        self.pid = pid
        self.cpu = cpu
        self.bytes = bytes
    }
}

package struct TemperatureEvent: Sendable, Codable, Equatable {
    package struct Contributor: Sendable, Codable, Equatable {
        package let name: String
        package let cpu: Double
    }

    package let date: Date
    package let celsius: Double
    package let apps: [Contributor]

    package init(date: Date, celsius: Double, loads: [AppLoad]) {
        self.date = date
        self.celsius = celsius
        apps = loads.prefix(5).map { Contributor(name: $0.name, cpu: $0.cpu) }
    }
}

// One instance belongs to the utility sampling task. Only its five rows and
// bounded history cross to the UI. No arguments, environments or shell commands.
package struct ProcessActivity: Sendable {
    struct Counter: Sendable {
        let name: String
        let start: UInt64
        let ticks: UInt64
        let bytes: UInt64
    }

    private var previous: [Int32: Counter] = [:]
    private var lastTime: UInt64?
    private var hot = false
    private let file: URL?
    package private(set) var events: [TemperatureEvent] = []
    package private(set) var saveFailed = false

    package init(file: URL? = nil) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([TemperatureEvent].self, from: data) {
            events = Array(saved.prefix(20))
        }
    }

    // Use the outer bundle to group app helpers, or the executable basename
    // for standalone programs. Never fall back to a process title or argv.
    static func label(for path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/")
        guard let last = parts.last else { return nil }
        let label = parts.first(where: { $0.hasSuffix(".app") }).map { String($0.dropLast(4)) } ?? String(last)
        guard !label.isEmpty, label.count <= 64, !label.contains("--"),
              label.rangeOfCharacter(from: .controlCharacters) == nil,
              !label.contains("="), !label.contains(":") else { return nil }
        return label
    }

    static func currentUserPIDs() -> ArraySlice<pid_t> {
        // proc_listpids returns byte counts. Never fall back to an all-user scan.
        let uid = getuid()
        let stride = MemoryLayout<pid_t>.stride
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard bytes > 0 else { return [] }
        var ids = [pid_t](repeating: 0, count: Int(bytes) / stride + 64)
        let size = Int32(ids.count * stride)
        let copied = proc_listpids(UInt32(PROC_UID_ONLY), uid, &ids, size)
        guard copied > 0 else { return [] }
        return ids.prefix(Int(copied) / stride)
    }

    // A PID may have changed owner between enumeration and reading its executable.
    static func belongsToCurrentUser(_ pid: pid_t) -> Bool {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return false }
        let uid = getuid()
        return info.pbsi_uid == uid && info.pbsi_ruid == uid
    }

    package mutating func sample() -> [AppLoad] {
        var path = [CChar](repeating: 0, count: 4096)
        var counters: [Int32: Counter] = [:]
        for pid in Self.currentUserPIDs() where pid > 0 {
            var usage = rusage_info_v0()
            let result = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
                }
            }
            guard result == 0 else { continue }
            let start = usage.ri_proc_start_abstime
            let name: String
            if let old = previous[pid], old.start == start {
                name = old.name
            } else {
                guard proc_pidpath(pid, &path, 4096) > 0,
                      let value = path.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }),
                      let label = Self.label(for: value) else { continue }
                name = label
            }
            guard Self.belongsToCurrentUser(pid) else { continue }
            counters[pid] = Counter(name: name, start: start, ticks: usage.ri_user_time + usage.ri_system_time,
                                    bytes: usage.ri_resident_size)
        }
        return rank(counters, now: mach_absolute_time(), cores: ProcessInfo.processInfo.activeProcessorCount)
    }

    mutating func rank(_ counters: [Int32: Counter], now: UInt64, cores: Int) -> [AppLoad] {
        defer { previous = counters; lastTime = now }
        guard let lastTime, now > lastTime, cores > 0 else { return [] }
        let capacity = Double(now - lastTime) * Double(cores)
        var grouped: [String: AppLoad] = [:]
        var busiest: [String: Double] = [:]
        for (pid, current) in counters {
            // Reused PIDs and newly launched apps must not inherit lifetime CPU.
            let old = previous[pid]
            let base: UInt64
            if let old, old.start == current.start {
                base = old.ticks
            } else if current.start >= lastTime {
                base = 0
            } else { continue }
            guard current.ticks >= base else { continue }
            let cpu = Double(current.ticks - base) * 100 / capacity
            var row = grouped[current.name] ?? AppLoad(name: current.name, pid: pid, cpu: 0, bytes: 0)
            row.cpu = min(100, row.cpu + cpu)
            row.bytes += current.bytes
            if cpu > busiest[current.name, default: -1] {
                row.pid = pid
                busiest[current.name] = cpu
            }
            grouped[current.name] = row
        }
        return Array(grouped.values.sorted {
            $0.cpu == $1.cpu ? $0.name < $1.name : $0.cpu > $1.cpu
        }.prefix(5))
    }

    // Process readings in order, writing history at most once per CPU window.
    package mutating func observe(_ samples: [(Date, Double)], loads: [AppLoad]) {
        var changed = false
        for (date, celsius) in samples where celsius.isFinite {
            guard celsius >= 80 else { hot = false; continue }
            if hot, let first = events.first {
                guard celsius > first.celsius else { continue }
                events.removeFirst()
            }
            hot = true
            events.insert(TemperatureEvent(date: date, celsius: celsius, loads: loads), at: 0)
            if events.count > 20 { events.removeLast() }
            changed = true
        }
        guard changed, let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(events).write(to: file, options: .atomic)
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }
}
