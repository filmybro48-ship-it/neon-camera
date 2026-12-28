import Foundation

/// Explicit Sendable transfer box for uniquely owned Foundation/AVFoundation/CoreVideo
/// reference types crossing serialized queue boundaries under Swift 6 strict concurrency.
public final class AGUncheckedSendableBox<Value>: @unchecked Sendable {
    public let value: Value
    public init(_ value: Value) {
        self.value = value
    }
}

/// Architecture-independent IEEE-754 binary16 (half-precision) <-> binary32 (Float) converter.
/// Works identically on arm64 (iPhone 17 Pro Max / Apple Silicon) AND x86_64 (Intel CI Simulator)
/// without depending on arm64-only 16-bit floating-point compiler intrinsics.
public enum AGHalfFloat {
    public static func toFloat(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = Int32((bits >> 10) & 0x1F)
        let frac = UInt32(bits & 0x03FF)

        if exp == 0 {
            if frac == 0 {
                return Float(bitPattern: sign)
            }
            var m = frac
            var e: Int32 = -14
            while (m & 0x0400) == 0 {
                m <<= 1
                e -= 1
            }
            m &= 0x03FF
            let fExp = UInt32(e + 127) << 23
            let fFrac = m << 13
            return Float(bitPattern: sign | fExp | fFrac)
        } else if exp == 31 {
            let fExp: UInt32 = 0xFF << 23
            let fFrac = frac << 13
            return Float(bitPattern: sign | fExp | fFrac)
        } else {
            let fExp = UInt32(exp - 15 + 127) << 23
            let fFrac = frac << 13
            return Float(bitPattern: sign | fExp | fFrac)
        }
    }

    public static func fromFloat(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int32((bits >> 23) & 0xFF) - 127
        let frac = bits & 0x007F_FFFF

        if exp == 128 {
            let hFrac: UInt16 = frac == 0 ? 0 : UInt16(max(1, frac >> 13))
            return sign | 0x7C00 | hFrac
        }
        if exp > 15 {
            return sign | 0x7BFF
        }
        if exp < -14 {
            if exp < -24 {
                return sign
            }
            let mant = (frac | 0x0080_0000) >> UInt32(-14 - exp + 13)
            return sign | UInt16(mant & 0x03FF)
        }
        let hExp = UInt16((exp + 15) << 10)
        let hFrac = UInt16(frac >> 13)
        return sign | hExp | hFrac
    }
}
