import AppKit
import Darwin
import Foundation
import HardwareSMC
import HardwareSensors
import LoadSampler
import MonitorAppCore
import ThermalControlCore

private func currentProcessStats() -> (rssMB: Double, cpuTimeSeconds: Double) {
    var basic = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &basic) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
        }
    }
    let rssMB = kr == KERN_SUCCESS ? Double(basic.resident_size) / (1024.0 * 1024.0) : 0.0

    var rusage = rusage_info_v4()
    let rkr = withUnsafeMutablePointer(to: &rusage) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rPtr in
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, rPtr)
        }
    }
    var cpuSec = 0.0
    if rkr == 0 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let nanosPerTick = Double(timebase.numer) / Double(max(1, timebase.denom))
        let totalTicks = Double(rusage.ri_user_time + rusage.ri_system_time)
        cpuSec = (totalTicks * nanosPerTick) / 1_000_000_000.0
    }
    return (rssMB, cpuSec)
}

private func runLiveVerification(durationSeconds: Int, intervalSeconds: Double, mode: ProfileMode) async {
    do {
        let connection = try SMCConnection(readOnly: true)
        defer { connection.close() }

        let smc = SMCClient(transport: connection)
        let reader = HardwareSensorReader(smc: smc)
        let loadSampler = SystemLoadSampler()
        var prefs = MonitorPreferences(profileMode: mode)
        prefs.pollingPolicy = PollingIntervalPolicy(acIntervalSeconds: intervalSeconds)

        let poller = HardwarePoller(
            sensorReader: reader,
            loadSampler: loadSampler,
            powerSourceProvider: LivePowerSourceProvider(),
            commandClient: nil,
            preferences: prefs
        )

        // Baseline sample to prime CPU tick delta & SMC #KEY cache
        _ = await poller.pollOnce()
        var activity = ProcessActivity()
        _ = activity.sample()
        var nextProcessSample = 5.0
        let startWall = Date().timeIntervalSinceReferenceDate
        let startStats = currentProcessStats()

        print("=== Mac16,10 Live MonitorApp Verification ===")
        print("Mode: \(mode.displayName) | Duration: \(durationSeconds)s | Interval: \(intervalSeconds)s")
        print("t(s)\tDie(°C)\tCPU%\tGPU%\tFan(RPM)\tTarget(RPM)\tRSS(MB)")

        var ticks = 0
        var maxDie = 0.0
        var maxRPM = 0.0
        var maxTarget = 0.0
        var peakRSS = startStats.rssMB

        while true {
            let elapsed = Date().timeIntervalSinceReferenceDate - startWall
            if elapsed >= Double(durationSeconds) {
                break
            }
            try? await Task.sleep(for: .seconds(intervalSeconds))
            let snap = await poller.pollOnce()
            let nowStats = currentProcessStats()
            ticks += 1

            let die = snap.primaryDieCelsius ?? 0.0
            let cpu = snap.load.cpuPercent ?? 0.0
            let gpu = snap.load.gpuPercent ?? 0.0
            let rpm = snap.primaryFanRPM ?? 0.0
            let target = snap.appliedTargetsRPM[0] ?? snap.fanSystem.fans.first?.targetRPM ?? rpm
            maxDie = max(maxDie, die)
            maxRPM = max(maxRPM, rpm)
            maxTarget = max(maxTarget, target)
            peakRSS = max(peakRSS, nowStats.rssMB)

            let tNow = Date().timeIntervalSinceReferenceDate - startWall
            if tNow >= nextProcessSample {
                let start = ContinuousClock.now
                let loads = activity.sample()
                print("Process sample: \(loads.count) groups shown in \(start.duration(to: .now))")
                nextProcessSample = tNow + 5
            }
            print(
                String(
                    format: "%.1f\t%.1f\t%.1f\t%.1f\t%.0f\t\t%.0f\t\t%.2f",
                    tNow, die, cpu, gpu, rpm, target, nowStats.rssMB
                )
            )
        }

        let endWall = Date().timeIntervalSinceReferenceDate
        let endStats = currentProcessStats()
        let wallElapsed = max(0.001, endWall - startWall)
        let cpuPercent = ((endStats.cpuTimeSeconds - startStats.cpuTimeSeconds) / wallElapsed) * 100.0
        let history = await poller.chartHistorySnapshot()

        print("--- Summary ---")
        print(String(format: "Ticks: %d | Elapsed: %.2fs", ticks, wallElapsed))
        print(String(format: "Avg App CPU: %.3f%% | Peak RSS: %.2f MB | RingBuffer: %.1f KB",
                     cpuPercent, peakRSS, Double(history.estimatedMemoryBytes) / 1024.0))
        print(String(format: "Peak Die: %.1f°C | Peak Actual Fan: %.0f RPM | Peak Computed Target: %.0f RPM",
                     maxDie, maxRPM, maxTarget))
    } catch {
        fputs("Live verification error: \(error)\n", stderr)
        exit(1)
    }
}

let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--render-screenshots") {
    let outDir = (idx + 1 < args.count) ? args[idx + 1] : "docs/screenshots"
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        ScreenshotRenderer.renderAll(to: outDir)
    }
} else if let idx = args.firstIndex(of: "--verify-live") {
    let duration = (idx + 1 < args.count ? Int(args[idx + 1]) : nil) ?? 12
    let interval = args.contains("--fast") ? 1.0 : 2.0
    let mode: ProfileMode = args.contains("--build-profile") ? .aggressiveBuild : .silent
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        await runLiveVerification(durationSeconds: duration, intervalSeconds: interval, mode: mode)
        fflush(stdout)
        sem.signal()
    }
    sem.wait()
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = MonitorAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
