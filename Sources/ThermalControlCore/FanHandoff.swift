import Foundation
import HardwareSMC
import Synchronization

/// Detected hardware fan control protocol.
public enum FanControlProtocol: String, Sendable, Equatable {
    /// Apple Silicon M5+: lowercase `F%dmd` mode key.
    case appleSiliconM5 = "AppleSilicon-M5 (F*md)"
    /// Apple Silicon M1–M4: uppercase `F%dMd` mode key (with optional `Ftst` unlock).
    case appleSiliconM1ToM4 = "AppleSilicon-M1..M4 (F*Md)"
    /// Intel Macs: `FS! ` 16-bit bitmask.
    case intelBitmask = "Intel (FS! )"
}

/// Hardware fan capability snapshot discovered once by `FanHandoff`.
public struct FanHardwareCapabilities: Sendable, Equatable {
    public struct FanBounds: Sendable, Equatable {
        public let index: Int
        public let minRPM: Double
        public let maxRPM: Double

        public init(index: Int, minRPM: Double, maxRPM: Double) {
            self.index = index
            self.minRPM = minRPM
            self.maxRPM = maxRPM
        }

        package var hasValidLimits: Bool {
            minRPM.isFinite && maxRPM.isFinite && minRPM >= 0 && maxRPM > 0 && maxRPM >= minRPM
        }

        public func clamp(_ rpm: Double) -> Double {
            let lower = min(minRPM, maxRPM)
            let upper = max(minRPM, maxRPM)
            guard rpm.isFinite else { return lower }
            return min(upper, max(lower, rpm))
        }
    }

    public let controlProtocol: FanControlProtocol
    public let hasFtst: Bool
    public let fans: [FanBounds]

    public init(controlProtocol: FanControlProtocol, hasFtst: Bool, fans: [FanBounds]) {
        self.controlProtocol = controlProtocol
        self.hasFtst = hasFtst
        self.fans = fans
    }

    public var fanCount: Int { fans.count }

    public func modeKey(for fanIndex: Int) -> String {
        switch controlProtocol {
        case .appleSiliconM5: return "F\(fanIndex)md"
        case .appleSiliconM1ToM4: return "F\(fanIndex)Md"
        case .intelBitmask: return "FS! "
        }
    }

    public func targetKey(for fanIndex: Int) -> String {
        "F\(fanIndex)Tg"
    }
}

/// Clock abstraction for deterministic, instant unit testing of `FanHandoff` timeouts and settles.
public protocol HandoffClock: Sendable {
    var nowSeconds: Double { get }
    func sleep(seconds: Double)
}

/// Production wall-clock implementation backed by `ContinuousClock` and `Thread.sleep`.
public final class SystemHandoffClock: HandoffClock, Sendable {
    private let startInstant = ContinuousClock.now

    public init() {}

    public var nowSeconds: Double {
        let elapsed = startInstant.duration(to: ContinuousClock.now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
    }

    public func sleep(seconds: Double) {
        guard seconds > 0 else { return }
        Thread.sleep(forTimeInterval: seconds)
    }
}

/// Virtual clock for deterministic unit tests (advances time immediately with zero real wait).
public final class VirtualHandoffClock: HandoffClock, Sendable {
    private struct State: Sendable {
        var now: Double = 0.0
        var sleepCalls: [Double] = []
    }

    private let state = Mutex(State())

    public init(initialSeconds: Double = 0.0) {
        state.withLock { $0.now = initialSeconds }
    }

    public var nowSeconds: Double {
        state.withLock { $0.now }
    }

    public var sleepCalls: [Double] {
        state.withLock { $0.sleepCalls }
    }

    public func sleep(seconds: Double) {
        guard seconds > 0 else { return }
        state.withLock {
            $0.now += seconds
            $0.sleepCalls.append(seconds)
        }
    }

    public func advance(by seconds: Double) {
        sleep(seconds: seconds)
    }
}

/// Errors emitted by `FanHandoff`.
public enum FanHandoffError: Error, Sendable, Equatable, CustomStringConvertible {
    case noFansDetected
    case unsupportedControlProtocol
    case invalidFanIndex(Int)
    case ftstWriteFailed(SMCError)
    case handoffTimedOut(failedFans: [Int], elapsedSeconds: Double)
    case handoffAborted
    case targetWriteFailed(fan: Int, error: SMCError)

    public var description: String {
        switch self {
        case .noFansDetected:
            return "No hardware fans detected (FNum == 0)"
        case .unsupportedControlProtocol:
            return "No supported SMC fan control key found (F0md, F0Md, or FS! )"
        case .invalidFanIndex(let idx):
            return "Invalid fan index: \(idx)"
        case .ftstWriteFailed(let err):
            return "Failed to write Ftst=1: \(err)"
        case .handoffTimedOut(let fans, let elapsed):
            return "Fan handoff timed out after \(String(format: "%.1f", elapsed))s for fans \(fans)"
        case .handoffAborted:
            return "Fan handoff aborted due to system sleep or shutdown"
        case .targetWriteFailed(let fan, let err):
            return "Failed to write target RPM for fan \(fan): \(err)"
        }
    }
}

/// Result of `FanHandoff.release()`.
public enum FanReleaseResult: Sendable, Equatable {
    case released
    case pendingRetry(stuckFans: [Int])
}

/// Thread-safe hardware fan takeover & release state machine.
/// Supports:
/// - M1–M4 (`F%dMd` + `Ftst` + 20s shared takeover budget + post-`Ftst=0` mode `0`/`3` verification)
/// - M5+ (`F%dmd`)
/// - Intel (`FS! ` bitmask)
public final class FanHandoff: Sendable {
    public struct TimingConfig: Sendable, Equatable {
        /// Settle delay after writing `Ftst = 1` before attempting mode takeover (default 500 ms).
        public let ftstSettleSeconds: Double
        /// Shared takeover budget across all fans (default 20.0 s for stopped M4 fans).
        public let sharedBudgetSeconds: Double
        /// Poll interval during takeover retries and release verification (default 100 ms).
        public let pollIntervalSeconds: Double
        /// How long `release()` keeps re-reading fan modes before declaring a fan stuck (default 1.0 s).
        /// M4 firmware flips `F%dMd` from 1 to 0/3 only some time after `Ftst = 0`, so an immediate
        /// single readback reports a normal release as stuck.
        public let releaseVerifySeconds: Double

        public init(
            ftstSettleSeconds: Double = 0.5,
            sharedBudgetSeconds: Double = 20.0,
            pollIntervalSeconds: Double = 0.1,
            releaseVerifySeconds: Double = 1.0
        ) {
            self.ftstSettleSeconds = max(0.0, ftstSettleSeconds)
            self.sharedBudgetSeconds = max(0.0, sharedBudgetSeconds)
            self.pollIntervalSeconds = max(0.001, pollIntervalSeconds)
            self.releaseVerifySeconds = max(0.0, releaseVerifySeconds)
        }
    }

    private struct State: Sendable {
        var capabilities: FanHardwareCapabilities?
        var requiresFtstVerification = false
        var manualFans: Set<Int> = []
        var appliedTargets: [Int: Double] = [:]
        var releasePending: Bool = false
    }

    private let client: SMCClient
    private let clock: any HandoffClock
    public let timing: TimingConfig
    private let state = Mutex(State())

    public init(
        client: SMCClient,
        clock: any HandoffClock = SystemHandoffClock(),
        timing: TimingConfig = TimingConfig()
    ) {
        self.client = client
        self.clock = clock
        self.timing = timing
    }

    public var isReleasePending: Bool {
        state.withLock { $0.releasePending }
    }

    public var activeManualFans: Set<Int> {
        state.withLock { $0.manualFans }
    }

    public var lastAppliedTargets: [Int: Double] {
        state.withLock { $0.appliedTargets }
    }

    /// Invalidates cached hardware capabilities (call on system wake).
    public func invalidateCapabilities() {
        state.withLock { $0.capabilities = nil }
    }

    /// Detects fan count, RPM bounds, `Ftst` availability, and control protocol (`F0md` / `F0Md` / `FS! `).
    @discardableResult
    public func detectCapabilities(forceRefresh: Bool = false) throws(FanHandoffError) -> FanHardwareCapabilities {
        if !forceRefresh, let cached = state.withLock({ $0.capabilities }) {
            return cached
        }

        // The write allowlist only supports single-digit fan IDs.
        guard let count = try? client.readUInt(key: "FNum", bypassInventory: true),
              (1...10).contains(count) else {
            throw .noFansDetected
        }
        let fanCount = Int(count)

        let proto: FanControlProtocol
        if (try? client.readUInt(key: "F0md", bypassInventory: true)) != nil {
            proto = .appleSiliconM5
        } else if (try? client.readUInt(key: "F0Md", bypassInventory: true)) != nil {
            proto = .appleSiliconM1ToM4
        } else if (try? client.readUInt(key: "FS! ", bypassInventory: true)) != nil {
            proto = .intelBitmask
        } else {
            throw .unsupportedControlProtocol
        }

        let hasFtst: Bool
        do {
            let info = try client.keyInfo(for: SMCKey("Ftst")!, bypassInventory: true)
            guard info.dataSize > 0 else { throw SMCError.codecError("Empty Ftst") }
            hasFtst = true
        } catch SMCError.keyNotFound {
            // A key that disappeared during a pending release still needs verification.
            hasFtst = state.withLock { $0.requiresFtstVerification }
        } catch {
            // A transient error must not silently disable Ftst verification.
            throw .unsupportedControlProtocol
        }

        var bounds: [FanHardwareCapabilities.FanBounds] = []
        bounds.reserveCapacity(fanCount)
        for idx in 0..<fanCount {
            let minRPM = (try? client.readDouble(key: "F\(idx)Mn", bypassInventory: true)) ?? 0.0
            // Mode discovery must still work for release when RPM telemetry is unavailable.
            let maxRPM = (try? client.readDouble(key: "F\(idx)Mx", bypassInventory: true)) ?? 0.0
            bounds.append(FanHardwareCapabilities.FanBounds(index: idx, minRPM: minRPM, maxRPM: maxRPM))
        }

        let caps = FanHardwareCapabilities(
            controlProtocol: proto,
            hasFtst: hasFtst,
            fans: bounds
        )
        state.withLock {
            $0.requiresFtstVerification = hasFtst
            $0.capabilities = bounds.allSatisfy(\.hasValidLimits) ? caps : nil
        }
        return caps
    }

    /// Acquires manual control (if not already manual) and writes hardware-clamped `F%dTg` target RPMs.
    /// Rolls back cleanly to automatic control on any partial failure, takeover timeout, or abort signal.
    @discardableResult
    public func acquire(
        targets: [Int: Double],
        shouldAbort: @Sendable () -> Bool = { false }
    ) throws(FanHandoffError) -> [Int: Double] {
        if shouldAbort() {
            throw .handoffAborted
        }
        let caps = try detectCapabilities()
        guard !targets.isEmpty else {
            return [:]
        }

        // Validate indices and clamp RPMs to hardware [F%dMn, F%dMx]
        var clampedTargets: [Int: Double] = [:]
        for (fanIndex, requestedRPM) in targets {
            guard fanIndex >= 0 && fanIndex < caps.fanCount else {
                throw .invalidFanIndex(fanIndex)
            }
            guard caps.fans[fanIndex].hasValidLimits else {
                if !activeManualFans.isEmpty { _ = release() }
                throw .targetWriteFailed(fan: fanIndex, error: .codecError("Invalid fan RPM limits"))
            }
            clampedTargets[fanIndex] = caps.fans[fanIndex].clamp(requestedRPM)
        }

        let sortedIndices = clampedTargets.keys.sorted()

        // 1. Check which fans still need manual mode acquisition
        var pendingFans = sortedIndices.filter { !isFanManual(index: $0, caps: caps) }

        if !pendingFans.isEmpty {
            // 2. If Ftst exists, write Ftst = 1 and wait 500 ms settle delay (sliced for fast abort response)
            if caps.hasFtst {
                let currentFtst = (try? client.readUInt(key: "Ftst", bypassInventory: true)) ?? 0
                if currentFtst != 1 {
                    if shouldAbort() {
                        throw .handoffAborted
                    }
                    do {
                        try client.writeUInt(key: "Ftst", value: 1, bypassInventory: true)
                    } catch {
                        throw .ftstWriteFailed(error)
                    }
                    var remainingSettle = timing.ftstSettleSeconds
                    while remainingSettle > 0 {
                        if shouldAbort() {
                            _ = release()
                            throw .handoffAborted
                        }
                        let slice = min(timing.pollIntervalSeconds, remainingSettle)
                        clock.sleep(seconds: slice)
                        remainingSettle -= slice
                    }
                }
            }

            // 3. Shared 20-second takeover budget across all pending fans
            let startTime = clock.nowSeconds
            let deadline = startTime + timing.sharedBudgetSeconds

            while !pendingFans.isEmpty {
                if shouldAbort() {
                    _ = release()
                    throw .handoffAborted
                }

                switch caps.controlProtocol {
                case .appleSiliconM5, .appleSiliconM1ToM4:
                    var stillPending: [Int] = []
                    for fanIndex in pendingFans {
                        let modeKey = caps.modeKey(for: fanIndex)
                        _ = try? client.writeUInt(key: modeKey, value: 1, bypassInventory: true)
                        if isFanManual(index: fanIndex, caps: caps) {
                            continue
                        } else {
                            stillPending.append(fanIndex)
                        }
                    }
                    pendingFans = stillPending

                case .intelBitmask:
                    let currentMask = (try? client.readUInt(key: "FS! ", bypassInventory: true)) ?? 0
                    var desiredMask = currentMask
                    for fanIndex in pendingFans {
                        desiredMask |= (UInt64(1) << UInt64(fanIndex))
                    }
                    _ = try? client.writeUInt(key: "FS! ", value: desiredMask, bypassInventory: true)
                    pendingFans = pendingFans.filter { !isFanManual(index: $0, caps: caps) }
                }

                if pendingFans.isEmpty {
                    break
                }

                if shouldAbort() {
                    _ = release()
                    throw .handoffAborted
                }

                let now = clock.nowSeconds
                if now >= deadline {
                    let elapsed = now - startTime
                    _ = release()
                    throw .handoffTimedOut(failedFans: pendingFans, elapsedSeconds: elapsed)
                }

                let remaining = deadline - now
                clock.sleep(seconds: min(timing.pollIntervalSeconds, remaining))
            }
        }

        if shouldAbort() {
            _ = release()
            throw .handoffAborted
        }

        // 4. All target fans confirmed in manual mode — write clamped F%dTg targets
        for fanIndex in sortedIndices {
            let targetRPM = clampedTargets[fanIndex]!
            let targetKey = caps.targetKey(for: fanIndex)
            do {
                try client.writeDouble(key: targetKey, value: targetRPM, bypassInventory: true)
            } catch {
                _ = release()
                throw .targetWriteFailed(fan: fanIndex, error: error)
            }
        }

        state.withLock { s in
            s.manualFans.formUnion(sortedIndices)
            for (k, v) in clampedTargets {
                s.appliedTargets[k] = v
            }
            s.releasePending = false
        }

        return clampedTargets
    }

    /// Releases all fans back to macOS automatic control.
    /// - Never writes `F%dTg = 0` on mode-controlled Apple Silicon fans.
    /// - On M1–M4 with `Ftst`, performs fresh readback *after* `Ftst = 0` and accepts mode `0` (auto) or `3` (system).
    /// - Sets `isReleasePending = true` if any fan fails verification so watchdog ticks can retry.
    @discardableResult
    public func release() -> FanReleaseResult {
        guard let caps = try? detectCapabilities(),
              activeManualFans.allSatisfy({ $0 < caps.fanCount }) else {
            // An unreadable controller cannot confirm a handoff. Keep the last known
            // fan IDs so the watchdog can finish it after a wake or transient failure.
            return state.withLock { s in
                s.releasePending = true
                return .pendingRetry(stuckFans: s.manualFans.sorted())
            }
        }

        let allFans = Array(0..<caps.fanCount)

        // 1. Write automatic mode for every fan (do NOT write F%dTg = 0 on mode-controlled Apple Silicon)
        switch caps.controlProtocol {
        case .appleSiliconM5, .appleSiliconM1ToM4:
            for fanIndex in allFans {
                let modeKey = caps.modeKey(for: fanIndex)
                _ = try? client.writeUInt(key: modeKey, value: 0, bypassInventory: true)
            }
        case .intelBitmask:
            _ = try? client.writeUInt(key: "FS! ", value: 0, bypassInventory: true)
        }

        // 2. Clear Ftst = 0 if present
        if caps.hasFtst {
            _ = try? client.writeUInt(key: "Ftst", value: 0, bypassInventory: true)
        }

        // 3. Fresh readback verification (critical for M4 where F0Md=0 fails while Ftst=1
        //    and transitions to mode 0 or 3 only after Ftst=0). The transition lags the
        //    Ftst write, so keep re-reading for `releaseVerifySeconds` before calling a fan stuck.
        func unverifiedFans() -> [Int] {
            if caps.hasFtst, (try? client.readUInt(key: "Ftst", bypassInventory: true)) != 0 {
                return allFans
            }
            return allFans.filter { !isFanReleased(index: $0, caps: caps) }
        }
        var stuckFans = unverifiedFans()
        var remainingVerify = timing.releaseVerifySeconds
        while !stuckFans.isEmpty && remainingVerify > 0 {
            let slice = min(timing.pollIntervalSeconds, remainingVerify)
            clock.sleep(seconds: slice)
            remainingVerify -= slice
            stuckFans = unverifiedFans()
        }

        if stuckFans.isEmpty {
            state.withLock { s in
                s.manualFans.removeAll()
                s.appliedTargets.removeAll()
                s.releasePending = false
            }
            return .released
        } else {
            state.withLock { s in
                s.manualFans = Set(stuckFans)
                s.releasePending = true
            }
            return .pendingRetry(stuckFans: stuckFans)
        }
    }

    /// Retries `release()` if a previous release left `isReleasePending == true`.
    @discardableResult
    public func retryPendingReleaseIfNeeded() -> FanReleaseResult? {
        guard isReleasePending else { return nil }
        client.invalidateCaches()
        invalidateCapabilities()
        return release()
    }

    // MARK: - Helpers

    private func isFanManual(index: Int, caps: FanHardwareCapabilities) -> Bool {
        switch caps.controlProtocol {
        case .appleSiliconM5, .appleSiliconM1ToM4:
            let modeKey = caps.modeKey(for: index)
            guard let mode = try? client.readUInt(key: modeKey, bypassInventory: true) else {
                return false
            }
            return mode == 1
        case .intelBitmask:
            guard let mask = try? client.readUInt(key: "FS! ", bypassInventory: true) else {
                return false
            }
            return (mask & (UInt64(1) << UInt64(index))) != 0
        }
    }

    private func isFanReleased(index: Int, caps: FanHardwareCapabilities) -> Bool {
        switch caps.controlProtocol {
        case .appleSiliconM1ToM4:
            let modeKey = caps.modeKey(for: index)
            guard let mode = try? client.readUInt(key: modeKey, bypassInventory: true) else {
                return false
            }
            // M4 firmware reports either 0 (auto) or 3 (system) once Ftst = 0 returns control.
            return mode == 0 || mode == 3
        case .appleSiliconM5:
            let modeKey = caps.modeKey(for: index)
            guard let mode = try? client.readUInt(key: modeKey, bypassInventory: true) else {
                return false
            }
            return mode == 0
        case .intelBitmask:
            guard let mask = try? client.readUInt(key: "FS! ", bypassInventory: true) else {
                return false
            }
            return (mask & (UInt64(1) << UInt64(index))) == 0
        }
    }
}
