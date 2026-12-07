import Foundation

/// Bit-exact 32-bit unsigned integer hash, random, and lattice helpers
/// matching `shared/hash.wgsl` and `shared/hash.glsl`.
public enum NoisemakerHash {
    public static func hashU32(_ u: UInt32) -> UInt32 {
        let state = u &* 747_796_405 &+ 2_891_336_453
        let shift = (state >> 28) &+ 4
        let word = ((state >> shift) ^ state) &* 277_803_737
        return (word >> 22) ^ word
    }

    public static func hashUVec2(_ x: UInt32, _ y: UInt32) -> UInt32 {
        hashU32(x ^ hashU32(y))
    }

    public static func hashUVec3(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 {
        hashU32(x ^ hashU32(y ^ hashU32(z)))
    }

    public static func hashUVec4(_ x: UInt32, _ y: UInt32, _ z: UInt32, _ w: UInt32) -> UInt32 {
        hashU32(x ^ hashU32(y ^ hashU32(z ^ hashU32(w))))
    }

    public static func pcg3d(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> (UInt32, UInt32, UInt32) {
        var vx = x &* 1_664_525 &+ 1_013_904_223
        var vy = y &* 1_664_525 &+ 1_013_904_223
        var vz = z &* 1_664_525 &+ 1_013_904_223
        vx = vx &+ (vy &* vz)
        vy = vy &+ (vz &* vx)
        vz = vz &+ (vx &* vy)
        vx ^= vx >> 16
        vy ^= vy >> 16
        vz ^= vz >> 16
        vx = vx &+ (vy &* vz)
        vy = vy &+ (vz &* vx)
        vz = vz &+ (vx &* vy)
        return (vx, vy, vz)
    }

    public static func hashToUnorm(_ h: UInt32) -> Float {
        Float(h >> 8) * (1.0 / 16_777_216.0)
    }

    public static func seedU32(_ seed: Int32) -> UInt32 {
        UInt32(bitPattern: seed)
    }

    public static func randU32(seed: UInt32, index: UInt32) -> UInt32 {
        hashUVec2(seed, index)
    }

    public static func randF32(seed: UInt32, index: UInt32) -> Float {
        hashToUnorm(randU32(seed: seed, index: index))
    }

    public static func latticeI32(_ x: Float) -> Int32 {
        Int32(floor(x))
    }

    public static func cellHash2(x: Int32, y: Int32, seed: UInt32) -> UInt32 {
        hashUVec3(UInt32(bitPattern: x), UInt32(bitPattern: y), seed)
    }

    public static func cellHash3(x: Int32, y: Int32, z: Int32, seed: UInt32) -> UInt32 {
        hashUVec4(UInt32(bitPattern: x), UInt32(bitPattern: y), UInt32(bitPattern: z), seed)
    }
}
