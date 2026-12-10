import Foundation
import Synchronization

/// Single JSONL telemetry record capturing thermal inputs, control decisions, and fan state.
public struct TelemetryLogEntry: Sendable, Encodable, Equatable {
    public let ts: String
    public let profile: String
    public let primaryC: Double?
    public let smoothedC: Double?
    public let rateCps: Double?
    public let cpuPct: Double?
    public let gpuPct: Double?
    public let curveFrac: Double?
    public let loadFloor: Double?
    public let rateBoost: Double?
    public let combinedFrac: Double?
    public let fanActualRPM: Double?
    public let fanTargetRPM: Double?
    public let appliedRPM: Double?
    public let fanMode: Int?
    public let helperErr: String?
    public let sensorWarn: String?

    public init(
        ts: String,
        profile: String,
        primaryC: Double?,
        smoothedC: Double?,
        rateCps: Double?,
        cpuPct: Double?,
        gpuPct: Double?,
        curveFrac: Double?,
        loadFloor: Double?,
        rateBoost: Double?,
        combinedFrac: Double?,
        fanActualRPM: Double?,
        fanTargetRPM: Double?,
        appliedRPM: Double?,
        fanMode: Int?,
        helperErr: String?,
        sensorWarn: String? = nil
    ) {
        self.ts = ts
        self.profile = profile
        self.primaryC = primaryC
        self.smoothedC = smoothedC
        self.rateCps = rateCps
        self.cpuPct = cpuPct
        self.gpuPct = gpuPct
        self.curveFrac = curveFrac
        self.loadFloor = loadFloor
        self.rateBoost = rateBoost
        self.combinedFrac = combinedFrac
        self.fanActualRPM = fanActualRPM
        self.fanTargetRPM = fanTargetRPM
        self.appliedRPM = appliedRPM
        self.fanMode = fanMode
        self.helperErr = helperErr
        self.sensorWarn = sensorWarn
    }
}

/// Lightweight, bounded, rotating JSONL telemetry logger (zero external dependencies).
/// Writes one compact JSON line per poll tick to `~/Library/Logs/FanPulse/metrics.jsonl`
/// and rotates to `metrics.1.jsonl` once `maxFileBytes` (default 2 MB) is exceeded.
public final class TelemetryLogger: Sendable {
    public static let defaultMaxFileBytes: UInt64 = 2 * 1024 * 1024 // 2 MB (~15k samples)

    public let fileURL: URL
    public let backupURL: URL
    public let maxFileBytes: UInt64

    private let lock = Mutex<Void>(())

    public static var defaultLogFileURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("FanPulse", isDirectory: true)
            .appendingPathComponent("metrics.jsonl", isDirectory: false)
    }

    public init(
        fileURL: URL = TelemetryLogger.defaultLogFileURL,
        maxFileBytes: UInt64 = TelemetryLogger.defaultMaxFileBytes
    ) {
        self.fileURL = fileURL
        let dir = fileURL.deletingLastPathComponent()
        let base = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension
        self.backupURL = dir.appendingPathComponent("\(base).1.\(ext)", isDirectory: false)
        self.maxFileBytes = max(4096, maxFileBytes)
    }

    /// Appends one `MonitorSnapshot` as a single JSONL line (fail-silent on I/O errors).
    public func record(snapshot: MonitorSnapshot) {
        let fan = snapshot.fanSystem.fans.first
        let eval = snapshot.evaluation
        let entry = TelemetryLogEntry(
            ts: ISO8601DateFormatter().string(from: Date(timeIntervalSinceReferenceDate: snapshot.timestamp)),
            profile: snapshot.profileMode.rawValue,
            primaryC: round1(snapshot.primaryDieCelsius),
            smoothedC: round1(eval?.smoothedPrimaryCelsius),
            rateCps: round2(eval?.rateCelsiusPerSec),
            cpuPct: round1(snapshot.load.cpuPercent),
            gpuPct: round1(snapshot.load.gpuPercent),
            curveFrac: round3(eval?.curveFraction),
            loadFloor: round3(eval?.loadFloorFraction),
            rateBoost: round3(eval?.rateBoostFraction),
            combinedFrac: round3(eval?.combinedFraction),
            fanActualRPM: round0(fan?.actualRPM),
            fanTargetRPM: round0(fan?.targetRPM),
            appliedRPM: round0(snapshot.appliedTargetsRPM[fan?.index ?? 0]),
            fanMode: fan?.mode,
            helperErr: snapshot.helperError,
            sensorWarn: snapshot.sensorWarning
        )
        record(entry: entry)
    }

    public func record(entry: TelemetryLogEntry) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A) // '\n'

        lock.withLock { _ in
            let fm = FileManager.default
            let dir = fileURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
               let size = attrs[.size] as? UInt64,
               size + UInt64(data.count) > maxFileBytes {
                try? fm.removeItem(at: backupURL)
                try? fm.moveItem(at: fileURL, to: backupURL)
            }

            if !fm.fileExists(atPath: fileURL.path) {
                fm.createFile(atPath: fileURL.path, contents: nil)
            }

            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }

    private func round0(_ v: Double?) -> Double? {
        guard let v, v.isFinite else { return nil }
        return v.rounded()
    }

    private func round1(_ v: Double?) -> Double? {
        guard let v, v.isFinite else { return nil }
        return (v * 10.0).rounded() / 10.0
    }

    private func round2(_ v: Double?) -> Double? {
        guard let v, v.isFinite else { return nil }
        return (v * 100.0).rounded() / 100.0
    }

    private func round3(_ v: Double?) -> Double? {
        guard let v, v.isFinite else { return nil }
        return (v * 1000.0).rounded() / 1000.0
    }
}
