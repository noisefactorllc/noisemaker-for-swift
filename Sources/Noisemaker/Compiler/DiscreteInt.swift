import Foundation

/// Exact IEEE-754 binary64 discrete integer rounding and range admission.
public enum DiscreteInt {
    public static let limit: Double = 16_777_216.0 // 2^24
    private static let exactIntegerThreshold: Double = 4_503_599_627_370_496.0 // 2^52

    public struct CoercionResult: Equatable, Sendable {
        public let ok: Bool
        public let value: Double
        public let rounded: Double
        public let outOfRange: Bool
    }

    /// Exact ECMAScript `Math.round` (half toward +infinity) on IEEE-754 binary64,
    /// avoiding `floor(x + 0.5)` rounding bugs at `0.49999999999999994` and `>= 2^52`,
    /// and canonicalizing discrete zero to `+0.0`.
    public static func jsMathRound(_ value: Double) -> Double {
        guard value.isFinite else { return value }
        if value == 0.0 { return 0.0 }
        if value >= -0.5 && value < 0.0 { return 0.0 }
        if value > 0.0 && value < 0.5 { return 0.0 }
        if abs(value) >= exactIntegerThreshold { return value }
        let floored = floor(value)
        let rounded = (value - floored >= 0.5) ? (floored + 1.0) : floored
        return rounded == 0.0 ? 0.0 : rounded
    }

    /// Rounds first with `jsMathRound`, refuses non-finite values and `|round(value)| >= 2^24`,
    /// then clamps into `[min, max]` and canonicalizes zero to `+0.0`.
    public static func coerce(_ raw: Double, min: Double? = nil, max: Double? = nil) -> CoercionResult {
        guard raw.isFinite else {
            return CoercionResult(ok: false, value: 0.0, rounded: raw, outOfRange: false)
        }
        let rounded = jsMathRound(raw)
        guard rounded.isFinite, abs(rounded) < limit else {
            return CoercionResult(ok: false, value: 0.0, rounded: rounded, outOfRange: false)
        }
        var clamped = rounded
        var outOfRange = false
        if let min, min.isFinite, clamped < min {
            clamped = min
            outOfRange = true
        } else if let max, max.isFinite, clamped > max {
            clamped = max
            outOfRange = true
        }
        if clamped == 0.0 { clamped = 0.0 }
        return CoercionResult(ok: true, value: clamped, rounded: rounded, outOfRange: outOfRange)
    }
}
