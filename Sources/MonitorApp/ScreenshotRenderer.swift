import AppKit
import Foundation
import HardwareSMC
import HardwareSensors
import HelperXPC
import LoadSampler
import MonitorAppCore
import SwiftUI
import ThermalControlCore

@MainActor
enum ScreenshotRenderer {
    static func renderAll(to outputDirectory: String) {
        let dirURL = URL(fileURLWithPath: outputDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let state = makeDemoState()

        let specs: [(MonitorTab, String)] = [
            (.live, "live-dark.png"),
            (.curve, "curve-dark.png"),
            (.settings, "settings-dark.png"),
            (.processes, "processes-dark.png"),
        ]

        for (tab, filename) in specs {
            if tab == .processes { state.language = .turkish }
            state.selectedTab = tab
            let root = ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(red: 0.115, green: 0.12, blue: 0.132))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    )
                PopoverRootView(state: state, onQuit: {})
            }
            .frame(width: 404, height: 610)
            .padding(18)
            .background(Color(red: 0.06, green: 0.065, blue: 0.075))
            .environment(\.colorScheme, .dark)

            let size = NSSize(width: 440, height: 646)
            let hostingView = NSHostingView(rootView: root)
            hostingView.frame = NSRect(origin: .zero, size: size)
            hostingView.appearance = NSAppearance(named: .darkAqua)

            let window = NSWindow(
                contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: .darkAqua)
            window.isOpaque = true
            window.contentView = hostingView
            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()

            // Run one short RunLoop turn so SwiftUI settles layout & Canvas
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))

            let pixelW = Int(size.width * 2)
            let pixelH = Int(size.height * 2)
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelW,
                pixelsHigh: pixelH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                fputs("ERROR: Failed to allocate bitmap for \(filename)\n", stderr)
                continue
            }
            rep.size = size
            hostingView.cacheDisplay(in: hostingView.bounds, to: rep)

            guard let pngData = rep.representation(using: .png, properties: [:]) else {
                fputs("ERROR: Failed to encode PNG for \(filename)\n", stderr)
                continue
            }

            let outURL = dirURL.appendingPathComponent(filename)
            do {
                try pngData.write(to: outURL)
                print("Rendered \(outURL.path) (\(pixelW)x\(pixelH))")
            } catch {
                fputs("ERROR: Could not write \(outURL.path): \(error)\n", stderr)
            }
        }
    }

    private static func makeDemoState() -> MonitorAppState {
        let transport = InMemorySMCTransport()
        let smc = SMCClient(transport: transport)
        let reader = HardwareSensorReader(smc: smc)
        let poller = HardwarePoller(
            sensorReader: reader,
            loadSampler: SystemLoadSampler(),
            powerSourceProvider: LivePowerSourceProvider(),
            commandClient: nil,
            preferences: MonitorPreferences(profileMode: .aggressiveBuild)
        )

        let suiteName = "com.fanpulse.screenshots.\(UUID().uuidString)"
        let tempDefaults = UserDefaults(suiteName: suiteName) ?? .standard
        let state = MonitorAppState(poller: poller, defaults: tempDefaults)
        state.language = .english
        state.preferences.profileMode = .aggressiveBuild
        state.processLoads = [
            AppLoad(name: "Brave Browser", pid: 15032, cpu: 12.4, bytes: 2_201_000_000),
            AppLoad(name: "Xcode", pid: 9304, cpu: 8.2, bytes: 1_815_000_000),
            AppLoad(name: "node", pid: 891, cpu: 6.1, bytes: 440_000_000),
            AppLoad(name: "OrbStack", pid: 622, cpu: 3.4, bytes: 982_000_000),
            AppLoad(name: "Terminal", pid: 1375, cpu: 2.1, bytes: 215_000_000)
        ]
        state.temperatureEvents = [
            TemperatureEvent(date: Date().addingTimeInterval(-900), celsius: 83.2, loads: state.processLoads),
            TemperatureEvent(date: Date().addingTimeInterval(-3300), celsius: 80.5, loads: Array(state.processLoads.dropFirst()))
        ]
        state.daemonStatus = .enabled

        // Realistic M4 build-workload history (36 samples)
        let now = Date().timeIntervalSinceReferenceDate
        let cpuTemps: [Double] = [
            46, 47, 47, 48, 50, 54, 60, 66, 71, 74, 76, 78,
            79, 80, 79, 78, 77, 76, 77, 78, 79, 78, 76, 75,
            74, 73, 72, 71, 72, 73, 74, 73, 72, 71, 72, 72.4
        ]
        let gpuTemps: [Double] = [
            41, 42, 42, 43, 44, 46, 49, 53, 56, 58, 60, 61,
            62, 63, 62, 61, 60, 59, 60, 61, 62, 61, 60, 59,
            58, 58, 57, 57, 58, 58, 59, 58, 57, 57, 58, 58.2
        ]
        let cpuLoads: [Double] = [
            12, 14, 15, 18, 42, 76, 88, 92, 94, 91, 89, 93,
            95, 92, 87, 84, 82, 85, 90, 93, 91, 86, 80, 74,
            72, 70, 68, 71, 75, 78, 76, 73, 70, 69, 71, 72
        ]
        let gpuLoads: [Double] = [
            6, 7, 8, 9, 14, 22, 28, 32, 35, 34, 30, 33,
            36, 35, 31, 28, 27, 29, 32, 34, 31, 28, 25, 22,
            21, 20, 19, 20, 22, 24, 23, 21, 20, 19, 21, 22
        ]
        let fanActual: [Double] = [
            1000, 1000, 1000, 1000, 1020, 1380, 1920, 2540, 3080, 3420, 3680, 3890,
            4050, 4120, 4100, 4020, 3960, 3900, 3940, 4010, 4050, 3980, 3860, 3720,
            3620, 3560, 3490, 3450, 3480, 3520, 3540, 3500, 3460, 3420, 3440, 3460
        ]
        let fanTarget: [Double] = [
            1000, 1000, 1000, 1000, 1550, 2400, 3100, 3550, 3850, 4050, 4150, 4200,
            4220, 4220, 4150, 4050, 3980, 3980, 4080, 4120, 4120, 4020, 3880, 3740,
            3650, 3580, 3520, 3520, 3560, 3580, 3580, 3520, 3480, 3460, 3480, 3480
        ]

        func points(_ values: [Double]) -> [ThermalHistoryPoint] {
            values.enumerated().map { idx, v in
                ThermalHistoryPoint(timestamp: now - Double(values.count - idx) * 2.0, value: v)
            }
        }

        state.chartHistory = ChartHistorySnapshot(
            cpuTemp: points(cpuTemps),
            gpuTemp: points(gpuTemps),
            cpuLoad: points(cpuLoads),
            gpuLoad: points(gpuLoads),
            fanActualRPM: points(fanActual),
            fanTargetRPM: points(fanTarget),
            estimatedMemoryBytes: 86_016
        )

        let readings: [TemperatureReading] = [
            TemperatureReading(id: "Tp01", name: "CPU P-Core 1", category: .cpuP, source: .smc, celsius: 72.4),
            TemperatureReading(id: "Te05", name: "CPU E-Core 1", category: .cpuE, source: .smc, celsius: 63.1),
            TemperatureReading(id: "Tg05", name: "GPU Cluster 1", category: .gpu, source: .smc, celsius: 58.2),
            TemperatureReading(id: "TH0a", name: "SSD / NAND", category: .storage, source: .iohid, celsius: 44.8),
        ]

        let fan = FanSnapshot(
            index: 0,
            label: "Fan 0",
            actualRPM: 3460,
            minRPM: 1000,
            maxRPM: 4900,
            targetRPM: 3480,
            mode: 1,
            modeKey: "F0Md"
        )

        let helperSnap = HelperStateSnapshot(
            protocolVersion: 1,
            hasActiveHold: true,
            ownerPID: 4790,
            appliedTargets: [0: 3480],
            thermalFloorActive: false,
            thermalFloorMaxCelsius: 72.4,
            isSleeping: false,
            releasePending: false,
            isTerminating: false,
            lastError: nil,
            helperPID: 4812
        )

        state.snapshot = MonitorSnapshot(
            timestamp: now,
            temperatures: readings,
            fanSystem: FanSystemSnapshot(fans: [fan], hasFtst: false, ftstValue: nil),
            load: SystemLoadSnapshot(cpuPercent: 72.0, gpuPercent: 22.0),
            powerSource: .ac,
            profileMode: .aggressiveBuild,
            evaluation: nil,
            appliedTargetsRPM: [0: 3480],
            helperState: helperSnap,
            helperError: nil,
            effectivePollIntervalSeconds: 2.0
        )

        return state
    }
}
