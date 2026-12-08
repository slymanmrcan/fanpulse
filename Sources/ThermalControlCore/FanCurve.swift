import Foundation

/// A control point mapping temperature (°C) to normalized fan speed fraction (`0.0...1.0`).
public struct CurvePoint: Sendable, Equatable, Hashable {
    public let celsius: Double
    public let speedFraction: Double

    public init(celsius: Double, speedFraction: Double) {
        self.celsius = celsius
        self.speedFraction = min(1.0, max(0.0, speedFraction))
    }
}

/// Interpolation mode for `FanCurve`.
public enum CurveInterpolation: String, Sendable, Equatable, Hashable {
    case linear
    /// Piecewise Cubic Hermite Interpolating Polynomial (Fritsch–Carlson monotone spline).
    /// Smooth and strictly shape-preserving (zero overshoot).
    case pchip
}

/// Deterministic temperature-to-fan-speed curve supporting Linear and PCHIP interpolation.
public struct FanCurve: Sendable, Equatable {
    public let points: [CurvePoint]
    public let interpolation: CurveInterpolation
    private let pchipSlopes: [Double]

    /// Creates a `FanCurve` from control points. Points are sorted by ascending temperature;
    /// duplicate temperatures keep the higher speed fraction (fail-hot).
    public init(points: [CurvePoint], interpolation: CurveInterpolation = .pchip) {
        let sorted = points.sorted { a, b in
            if a.celsius != b.celsius { return a.celsius < b.celsius }
            return a.speedFraction < b.speedFraction
        }

        var deduplicated: [CurvePoint] = []
        for pt in sorted {
            if let last = deduplicated.last, abs(last.celsius - pt.celsius) < 1e-9 {
                deduplicated[deduplicated.count - 1] = CurvePoint(
                    celsius: pt.celsius,
                    speedFraction: max(last.speedFraction, pt.speedFraction)
                )
            } else {
                deduplicated.append(pt)
            }
        }

        self.points = deduplicated
        self.interpolation = interpolation
        self.pchipSlopes = Self.computePCHIPSlopes(for: deduplicated)
    }

    /// Evaluates normalized fan speed fraction (`0.0...1.0`) at `celsius`.
    public func evaluate(celsius: Double) -> Double {
        guard !points.isEmpty, celsius.isFinite else { return 0.0 }
        if points.count == 1 {
            return points[0].speedFraction
        }
        if celsius <= points[0].celsius {
            return points[0].speedFraction
        }
        if celsius >= points[points.count - 1].celsius {
            return points[points.count - 1].speedFraction
        }

        // Locate segment [i, i + 1] where points[i].celsius <= celsius <= points[i + 1].celsius
        var lo = 0
        var hi = points.count - 2
        while lo <= hi {
            let mid = (lo + hi) / 2
            if celsius < points[mid].celsius {
                hi = mid - 1
            } else if celsius > points[mid + 1].celsius {
                lo = mid + 1
            } else {
                lo = mid
                break
            }
        }
        let i = min(max(0, lo), points.count - 2)
        let p0 = points[i]
        let p1 = points[i + 1]
        let h = p1.celsius - p0.celsius
        guard h > 0 else { return p1.speedFraction }

        let t = (celsius - p0.celsius) / h

        let raw: Double
        switch interpolation {
        case .linear:
            raw = p0.speedFraction + t * (p1.speedFraction - p0.speedFraction)
        case .pchip:
            let t2 = t * t
            let t3 = t2 * t
            let h00 = 2.0 * t3 - 3.0 * t2 + 1.0
            let h10 = t3 - 2.0 * t2 + t
            let h01 = -2.0 * t3 + 3.0 * t2
            let h11 = t3 - t2
            raw = h00 * p0.speedFraction
                + h10 * h * pchipSlopes[i]
                + h01 * p1.speedFraction
                + h11 * h * pchipSlopes[i + 1]
        }

        return min(1.0, max(0.0, raw))
    }

    /// Evaluates target RPM mapped onto `[minRPM, maxRPM]`.
    public func targetRPM(forCelsius celsius: Double, minRPM: Double, maxRPM: Double) -> Double {
        let fraction = evaluate(celsius: celsius)
        let span = max(0.0, maxRPM - minRPM)
        return minRPM + fraction * span
    }

    // MARK: - Fritsch–Carlson PCHIP Slopes

    private static func computePCHIPSlopes(for pts: [CurvePoint]) -> [Double] {
        let n = pts.count
        guard n >= 2 else { return Array(repeating: 0.0, count: n) }

        var h = [Double](repeating: 0.0, count: n - 1)
        var delta = [Double](repeating: 0.0, count: n - 1)
        for k in 0..<(n - 1) {
            h[k] = pts[k + 1].celsius - pts[k].celsius
            delta[k] = h[k] > 0 ? (pts[k + 1].speedFraction - pts[k].speedFraction) / h[k] : 0.0
        }

        if n == 2 {
            return [delta[0], delta[0]]
        }

        var d = [Double](repeating: 0.0, count: n)

        // Interior points: weighted harmonic mean when adjacent secants share sign; 0 otherwise.
        for k in 1..<(n - 1) {
            if delta[k - 1] * delta[k] <= 0.0 {
                d[k] = 0.0
            } else {
                let w1 = 2.0 * h[k] + h[k - 1]
                let w2 = h[k] + 2.0 * h[k - 1]
                d[k] = (w1 + w2) / (w1 / delta[k - 1] + w2 / delta[k])
            }
        }

        // Endpoint slopes (non-centered 3-point formula with monotonicity clamp).
        d[0] = endpointSlope(h0: h[0], h1: h[1], del0: delta[0], del1: delta[1])
        d[n - 1] = endpointSlope(h0: h[n - 2], h1: h[n - 3], del0: delta[n - 2], del1: delta[n - 3])

        return d
    }

    private static func endpointSlope(h0: Double, h1: Double, del0: Double, del1: Double) -> Double {
        guard h0 + h1 > 0 else { return del0 }
        var slope = ((2.0 * h0 + h1) * del0 - h0 * del1) / (h0 + h1)
        if !sameSign(slope, del0) {
            slope = 0.0
        } else if !sameSign(del0, del1) && abs(slope) > abs(3.0 * del0) {
            slope = 3.0 * del0
        }
        return slope
    }

    private static func sameSign(_ a: Double, _ b: Double) -> Bool {
        (a > 0 && b > 0) || (a < 0 && b < 0)
    }
}
