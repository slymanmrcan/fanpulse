import Foundation

/// Output produced by `FanTargetStabilizer` for a single fan on a control tick.
public struct StabilizedFanTarget: Sendable, Equatable {
    public let targetRPM: Double
    public let didChange: Bool
    public let inFallCooldown: Bool

    public init(targetRPM: Double, didChange: Bool, inFallCooldown: Bool) {
        self.targetRPM = targetRPM
        self.didChange = didChange
        self.inFallCooldown = inFallCooldown
    }
}

/// Asymmetric fan RPM stabilizer:
/// - Rising: 0s dwell (immediate response) + fast slew rate (default 650 RPM/s).
/// - Falling: 12–15s post-load cooldown before decreasing + gentle slew rate (default 140 RPM/s).
/// - Deadband (default 150 RPM) prevents micro-oscillations and unnecessary SMC writes.
/// - Emergency bypass jumps straight to `maxRPM` without dwell or slew limits.
public struct FanTargetStabilizer: Sendable, Equatable {
    public struct Config: Sendable, Equatable {
        /// Dwell before ramping UP (default 0.0s for immediate proactive cooling).
        public let riseDwellSeconds: Double
        /// Post-load cooldown before ramping DOWN (default 15.0s to flush chassis heat).
        public let fallCooldownSeconds: Double
        /// Maximum RPM increase per second (500–800 RPM/s recommended).
        public let riseSlewRateRPMPerSec: Double
        /// Maximum RPM decrease per second (120–150 RPM/s recommended).
        public let fallSlewRateRPMPerSec: Double
        /// Minimum RPM delta required before changing target (default 150 RPM).
        public let deadbandRPM: Double

        public init(
            riseDwellSeconds: Double = 0.0,
            fallCooldownSeconds: Double = 15.0,
            riseSlewRateRPMPerSec: Double = 650.0,
            fallSlewRateRPMPerSec: Double = 140.0,
            deadbandRPM: Double = 150.0
        ) {
            self.riseDwellSeconds = max(0.0, riseDwellSeconds)
            self.fallCooldownSeconds = max(0.0, fallCooldownSeconds)
            self.riseSlewRateRPMPerSec = max(1.0, riseSlewRateRPMPerSec)
            self.fallSlewRateRPMPerSec = max(1.0, fallSlewRateRPMPerSec)
            self.deadbandRPM = max(0.0, deadbandRPM)
        }
    }

    public let config: Config
    public private(set) var currentTargetRPM: Double?
    private var riseDwellElapsed: Double = 0.0
    private var fallCooldownElapsed: Double = 0.0

    public init(config: Config = Config()) {
        self.config = config
    }

    public mutating func reset() {
        currentTargetRPM = nil
        riseDwellElapsed = 0.0
        fallCooldownElapsed = 0.0
    }

    public mutating func update(
        desiredRPM: Double,
        minRPM: Double,
        maxRPM: Double,
        dt: Double,
        emergencyBypass: Bool = false
    ) -> StabilizedFanTarget {
        let lower = min(minRPM, maxRPM)
        let upper = max(minRPM, maxRPM)
        let clampedDesired = min(upper, max(lower, desiredRPM.isFinite ? desiredRPM : lower))
        let safeDt = max(0.0, dt)

        // Emergency bypass: immediately command maxRPM with zero dwell/slew delay.
        if emergencyBypass {
            let changed = currentTargetRPM.map { abs($0 - upper) > 0.5 } ?? true
            currentTargetRPM = upper
            riseDwellElapsed = 0.0
            fallCooldownElapsed = 0.0
            return StabilizedFanTarget(targetRPM: upper, didChange: changed, inFallCooldown: false)
        }

        // First sample: adopt desired target immediately.
        guard let current = currentTargetRPM else {
            currentTargetRPM = clampedDesired
            return StabilizedFanTarget(targetRPM: clampedDesired, didChange: true, inFallCooldown: false)
        }

        let delta = clampedDesired - current
        let isBoundaryTarget = (abs(clampedDesired - lower) < 0.5) || (abs(clampedDesired - upper) < 0.5)

        // Deadband check (allow exact boundary convergence so fans can cleanly reach minRPM or maxRPM).
        if abs(delta) < 0.5 || (!isBoundaryTarget && abs(delta) < config.deadbandRPM) {
            riseDwellElapsed = 0.0
            fallCooldownElapsed = 0.0
            return StabilizedFanTarget(targetRPM: current, didChange: false, inFallCooldown: false)
        }

        if delta > 0 {
            // Rising target: reset fall cooldown, apply rise dwell (default 0s) and fast slew rate.
            fallCooldownElapsed = 0.0
            riseDwellElapsed += safeDt
            guard riseDwellElapsed >= config.riseDwellSeconds else {
                return StabilizedFanTarget(targetRPM: current, didChange: false, inFallCooldown: false)
            }
            let maxStep = safeDt > 0 ? config.riseSlewRateRPMPerSec * safeDt : delta
            let next = min(clampedDesired, current + maxStep)
            let changed = abs(next - current) > 0.5
            currentTargetRPM = next
            return StabilizedFanTarget(targetRPM: next, didChange: changed, inFallCooldown: false)
        } else {
            // Falling target: hold fan for post-load cooldown, then ramp down gently.
            riseDwellElapsed = 0.0
            fallCooldownElapsed += safeDt
            if fallCooldownElapsed < config.fallCooldownSeconds {
                return StabilizedFanTarget(targetRPM: current, didChange: false, inFallCooldown: true)
            }
            let maxStep = safeDt > 0 ? config.fallSlewRateRPMPerSec * safeDt : abs(delta)
            let next = max(clampedDesired, current - maxStep)
            let changed = abs(next - current) > 0.5
            currentTargetRPM = next
            return StabilizedFanTarget(targetRPM: next, didChange: changed, inFallCooldown: false)
        }
    }
}
