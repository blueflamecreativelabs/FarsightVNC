// SPDX-License-Identifier: GPL-3.0-or-later

/// Minimal fixed-purpose unsigned bignum: just enough for the Diffie-Hellman
/// exchange in Apple Remote Desktop authentication (modular exponentiation
/// with an odd modulus, via Montgomery multiplication).
struct BigUInt: Equatable, Sendable {
    /// Little-endian 32-bit limbs, no trailing zero limbs (except for zero itself: []).
    private(set) var limbs: [UInt32]

    init(limbs: [UInt32]) {
        self.limbs = limbs
        normalize()
    }

    init(_ value: UInt64) {
        self.init(limbs: [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)])
    }

    /// Big-endian bytes.
    init(bytes: [UInt8]) {
        var l = [UInt32]()
        var i = bytes.count
        while i > 0 {
            var limb: UInt32 = 0
            let start = max(0, i - 4)
            for b in bytes[start..<i] { limb = limb << 8 | UInt32(b) }
            l.append(limb)
            i = start
        }
        self.init(limbs: l)
    }

    private mutating func normalize() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    var isZero: Bool { limbs.isEmpty }
    var bitWidth: Int { limbs.isEmpty ? 0 : (limbs.count - 1) * 32 + (32 - limbs.last!.leadingZeroBitCount) }

    func bit(_ i: Int) -> Bool {
        let li = i / 32
        return li < limbs.count && (limbs[li] >> UInt32(i % 32)) & 1 == 1
    }

    /// Big-endian bytes left-padded to `length`.
    func bytes(length: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: length)
        for i in 0..<length {
            let li = i / 4
            guard li < limbs.count else { break }
            out[length - 1 - i] = UInt8(truncatingIfNeeded: limbs[li] >> UInt32((i % 4) * 8))
        }
        return out
    }

    static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        let n = max(a.count, b.count)
        for i in stride(from: n - 1, through: 0, by: -1) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    /// a -= b in place, assuming a >= b. Both padded to the same count.
    static func subtract(_ a: inout [UInt32], _ b: [UInt32]) {
        var borrow: Int64 = 0
        for i in 0..<a.count {
            var d = Int64(a[i]) - Int64(i < b.count ? b[i] : 0) - borrow
            if d < 0 { d += 1 << 32; borrow = 1 } else { borrow = 0 }
            a[i] = UInt32(d)
        }
    }

    var isOdd: Bool { limbs.first.map { $0 & 1 == 1 } ?? false }

    static func < (a: BigUInt, b: BigUInt) -> Bool { compare(a.limbs, b.limbs) < 0 }
    static func <= (a: BigUInt, b: BigUInt) -> Bool { compare(a.limbs, b.limbs) <= 0 }

    /// `self - 1`, for `self > 0`.
    var decremented: BigUInt {
        var l = limbs
        var i = 0
        while i < l.count {
            if l[i] > 0 { l[i] -= 1; break }
            l[i] = .max
            i += 1
        }
        return BigUInt(limbs: l)
    }

    /// `self ^ exponent mod modulus`. Throws unless `modulus` is odd and greater than 1
    /// (Montgomery multiplication requires it) — the modulus comes from the network.
    func power(_ exponent: BigUInt, modulus: BigUInt) throws -> BigUInt {
        guard modulus.isOdd, BigUInt(1) < modulus else {
            throw RFBError.authenticationFailed("Server sent an invalid Diffie-Hellman modulus")
        }
        let mont = Montgomery(modulus: modulus.limbs)
        let base = mont.reduce(limbs)
        var result = mont.one
        let b = mont.toMontgomery(base)
        for i in stride(from: exponent.bitWidth - 1, through: 0, by: -1) {
            result = mont.multiply(result, result)
            if exponent.bit(i) { result = mont.multiply(result, b) }
        }
        return BigUInt(limbs: mont.fromMontgomery(result))
    }
}

private struct Montgomery {
    let n: [UInt32]
    let s: Int
    let n0inv: UInt32
    let r2: [UInt32]

    init(modulus: [UInt32]) {
        n = modulus
        s = modulus.count
        // Newton iteration for n[0]^-1 mod 2^32, then negate.
        var inv: UInt32 = 1
        for _ in 0..<5 { inv = inv &* (2 &- n[0] &* inv) }
        n0inv = 0 &- inv
        // R^2 mod n by repeated doubling of 1.
        var x = [UInt32](repeating: 0, count: s + 1)
        x[0] = 1
        for _ in 0..<(2 * 32 * s) {
            var carry: UInt32 = 0
            for i in 0..<(s + 1) {
                let v = x[i]
                x[i] = v << 1 | carry
                carry = v >> 31
            }
            if BigUInt.compare(x, n) >= 0 { BigUInt.subtract(&x, n) }
        }
        r2 = Array(x[0..<s])
    }

    /// Reduces an arbitrary value below n (simple shift-subtract; used once per base).
    func reduce(_ a: [UInt32]) -> [UInt32] {
        if BigUInt.compare(a, n) < 0 { return pad(a) }
        var rem = [UInt32](repeating: 0, count: s + 1)
        let bits = a.count * 32
        for i in stride(from: bits - 1, through: 0, by: -1) {
            var carry: UInt32 = (a[i / 32] >> UInt32(i % 32)) & 1
            for j in 0..<(s + 1) {
                let v = rem[j]
                rem[j] = v << 1 | carry
                carry = v >> 31
            }
            if BigUInt.compare(rem, n) >= 0 { BigUInt.subtract(&rem, n) }
        }
        return Array(rem[0..<s])
    }

    func pad(_ a: [UInt32]) -> [UInt32] {
        var out = Array(a.prefix(s))
        while out.count < s { out.append(0) }
        return out
    }

    var one: [UInt32] { toMontgomery(pad([1])) }

    func toMontgomery(_ a: [UInt32]) -> [UInt32] { multiply(pad(a), r2) }

    func fromMontgomery(_ a: [UInt32]) -> [UInt32] { multiply(a, pad([1])) }

    /// CIOS Montgomery multiplication: a * b * R^-1 mod n.
    func multiply(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var t = [UInt32](repeating: 0, count: s + 2)
        for i in 0..<s {
            var c: UInt64 = 0
            let ai = UInt64(a[i])
            for j in 0..<s {
                let x = UInt64(t[j]) + ai * UInt64(b[j]) + c
                t[j] = UInt32(truncatingIfNeeded: x)
                c = x >> 32
            }
            var x = UInt64(t[s]) + c
            t[s] = UInt32(truncatingIfNeeded: x)
            t[s + 1] = UInt32(x >> 32)

            let m = UInt64(t[0] &* n0inv)
            x = UInt64(t[0]) + m * UInt64(n[0])
            c = x >> 32
            for j in 1..<s {
                x = UInt64(t[j]) + m * UInt64(n[j]) + c
                t[j - 1] = UInt32(truncatingIfNeeded: x)
                c = x >> 32
            }
            x = UInt64(t[s]) + c
            t[s - 1] = UInt32(truncatingIfNeeded: x)
            t[s] = t[s + 1] + UInt32(x >> 32)
        }
        var result = Array(t[0...s])
        if result[s] != 0 || BigUInt.compare(result, n) >= 0 { BigUInt.subtract(&result, n) }
        return Array(result[0..<s])
    }
}
