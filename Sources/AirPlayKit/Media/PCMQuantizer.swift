import Foundation

/// Float32 [-1, 1] → signed 16-bit.
///
/// * Scale 32768 (the inverse of the usual Int16 → Float division), so 16-bit sources pass
///   through bit-exactly.
/// * Samples that already sit on the 16-bit grid (16-bit sources, digital silence) are copied
///   exactly; everything else is TPDF-dithered (±1 LSB triangular) before rounding.
/// * Overs clip to [-32768, 32767] — never wrap. NaN/Inf become 0.
///
/// Allocation-free; one instance per stream (it carries the dither PRNG state).
struct PCMQuantizer {
    private var rng: UInt32 = 0x9E37_79B9
    var ditherEnabled = true
    /// Samples that needed requantization (diagnostics).
    private(set) var ditheredSamples: Int = 0
    private(set) var clippedSamples: Int = 0

    @inline(__always)
    private mutating func nextUniform() -> Float {
        // xorshift32 → [0, 1)
        rng ^= rng << 13
        rng ^= rng >> 17
        rng ^= rng << 5
        return Float(rng >> 8) * (1.0 / 16_777_216.0)
    }

    mutating func quantize(_ src: UnsafePointer<Float>, into dst: UnsafeMutablePointer<Int16>, count: Int) {
        var dithered = 0, clipped = 0
        for i in 0..<count {
            var s = src[i] * 32768
            guard s.isFinite else { dst[i] = 0; continue }
            let r = s.rounded()
            if r == s || !ditherEnabled {
                s = r
            } else {
                s = (s + (nextUniform() - nextUniform())).rounded()
                dithered += 1
            }
            if s > 32767 { s = 32767; clipped += 1 } else if s < -32768 { s = -32768; clipped += 1 }
            dst[i] = Int16(s)
        }
        ditheredSamples &+= dithered
        clippedSamples &+= clipped
    }
}
