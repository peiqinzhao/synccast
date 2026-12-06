import Foundation

/// Programme material with self-identifying timing markers, defined on the source's own frame
/// counter `n` (44.1 kHz, independent of timeline frame numbering).
///
/// Marker k sits at frame `n_k = firstOffset + k·period`:
///   * a NEGATIVE Hann pulse (half-width 32 frames) centred on `n_k` — the timing reference;
///   * 16 positive Hann pulses at `n_k + (j+1)·bitSpacing` for the set bits of
///     `(k & 0x7FFF) | parity << 15` (even parity) — the identity.
/// Around each marker (−400 … +3120 frames) the programme is silent; elsewhere it is a quiet
/// two-tone bed (−54 dBFS) so codecs and resamplers see ordinary non-zero audio.
/// Everything stays ≤ −40 dBFS, and every real device plays it at volume 0 anyway.
enum Markers {
    static let period: Int64 = 8_820            // 0.2 s
    static let firstOffset: Int64 = 4_410
    static let halfWidth: Int64 = 32
    static let bitSpacing: Int64 = 160
    static let bits = 16
    static let amplitude: Float = 0.01          // −40 dBFS
    static let bed: Float = 0.002               // −54 dBFS
    static let quietBefore: Int64 = 400
    static let quietAfter: Int64 = Int64(bits + 1) * bitSpacing + 400

    static func frame(ofMarker k: Int) -> Int64 { firstOffset + Int64(k) * period }

    static func code(_ k: Int) -> UInt16 {
        let id = UInt16(k & 0x7FFF)
        let parity = UInt16(id.nonzeroBitCount & 1)
        return id | parity << 15
    }

    /// Hann pulse value at distance `d` (frames) from its centre.
    @inline(__always) static func hann(_ d: Int64) -> Float {
        if d <= -halfWidth || d >= halfWidth { return 0 }
        return Float(0.5 + 0.5 * cos(Double.pi * Double(d) / Double(halfWidth)))
    }

    /// Fills interleaved stereo `buf` with source frames `n0 ..< n0+count`.
    static func fill(_ buf: UnsafeMutablePointer<Float>, from n0: Int64, count: Int) {
        for i in 0..<count {
            let n = n0 + Int64(i)
            let rel = n - firstOffset
            // Marker whose quiet zone may contain n.
            let k = Int((Double(rel + quietBefore) / Double(period)).rounded(.down))
            let d = rel - Int64(k) * period
            var l: Float = 0, r: Float = 0
            if k >= 0 && d >= -quietBefore && d < quietAfter {
                if d < halfWidth { l = -amplitude * hann(d) }
                else {
                    let j = Int((Double(d) / Double(bitSpacing)).rounded()) - 1
                    if j >= 0 && j < bits && (code(k) >> UInt16(j)) & 1 == 1 {
                        l = amplitude * hann(d - Int64(j + 1) * bitSpacing)
                    }
                }
                r = l
            } else {
                let t = Double(n) / 44_100
                l = bed * Float(sin(2 * Double.pi * 1_000 * t))
                r = bed * Float(sin(2 * Double.pi * 1_500 * t))
            }
            buf[2 * i] = l
            buf[2 * i + 1] = r
        }
    }

    struct Detection { var id: Int; var sample: Double }

    /// Finds markers in a recorded mono signal at `rate` Hz. Returns sub-sample centroids of the
    /// negative timing pulse of every marker whose identity decodes cleanly (markers crossing a
    /// re-lock fade, a dropout or a splice are rejected by amplitude / parity checks).
    static func detect(_ x: [Float], rate: Double, rejected: inout Int) -> [Detection] {
        let scale = rate / 44_100
        let w = Int((Double(halfWidth) * scale).rounded(.up))
        let a = amplitude
        var out: [Detection] = []
        var i = 0
        let n = x.count
        let codeSpan = Int(Double(Int64(bits + 1) * bitSpacing + halfWidth) * scale) + 8
        while i < n {
            guard x[i] < -0.5 * a else { i += 1; continue }
            var p = i
            var j = i
            while j < min(n, i + 2 * w) { if x[j] < x[p] { p = j }; j += 1 }
            let span = Int(Double(w) * 2.5)
            guard p - span >= 0, p + codeSpan < n else { i = p + w; continue }
            let peak = -x[p]
            guard peak > 0.8 * a && peak < 1.2 * a else { rejected += 1; i = p + 2 * w; continue }
            let floor = Double(peak) * 0.02
            var s = 0.0, sw = 0.0
            for k in (p - span)...(p + span) {
                let v = Double(-x[k]) - floor
                if v > 0 { s += v * Double(k); sw += v }
            }
            let centre = s / sw
            var code: UInt16 = 0
            var ok = true
            for b in 0..<bits {
                let c = centre + Double(Int64(b + 1) * bitSpacing) * scale
                let lo = Int(c.rounded()) - 5, hi = Int(c.rounded()) + 5
                var mx: Float = -1, mn: Float = 1
                for k in lo...hi { mx = max(mx, x[k]); mn = min(mn, x[k]) }
                if mn < -0.3 * a { ok = false; break }
                if mx > 0.8 * a && mx < 1.2 * a { code |= 1 << UInt16(b) }
                else if mx > 0.3 * a { ok = false; break }
            }
            let id = Int(code & 0x7FFF)
            if ok && (id.nonzeroBitCount & 1) == Int(code >> 15) {
                out.append(Detection(id: id, sample: centre))
            } else {
                rejected += 1
            }
            i = p + codeSpan
        }
        return out
    }
}
