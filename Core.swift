// The parts with no audio hardware or network in them, so tests can run anywhere.
import Foundation

/// Float samples to 24-bit little-endian PCM. Returns the bytes and the loudest sample.
func pcm24(_ p: UnsafePointer<Float32>, count n: Int) -> (Data, Float) {
    var out = Data(count: n * 3), peak: Float = 0
    out.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) in
        for i in 0..<n {
            let x = p[i].isFinite ? max(-1, min(1, p[i])) : 0
            peak = max(peak, abs(x))
            let v = Int32((x * 8_388_607).rounded())
            o[i * 3] = UInt8(truncatingIfNeeded: v)
            o[i * 3 + 1] = UInt8(truncatingIfNeeded: v >> 8)
            o[i * 3 + 2] = UInt8(truncatingIfNeeded: v >> 16)
        }
    }
    return (out, peak)
}

/// Header of a WAV that never ends: stereo, 24-bit.
func wavHeader(rate: Double) -> Data {
    var d = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    d.append(contentsOf: "RIFF".utf8); u32(0xFFFF_FFFF); d.append(contentsOf: "WAVEfmt ".utf8)
    u32(16); u16(1); u16(2); u32(UInt32(rate)); u32(UInt32(rate * 6)); u16(6); u16(24)
    d.append(contentsOf: "data".utf8); u32(0xFFFF_FFDB)
    return d
}

/// Keeps the speaker's buffer near the target. The two clocks are not synced, so the lag drifts over hours.
/// When the speaker runs dry its lag jumps up. Cutting it back would only cause the next cut, so the longer lag stays.
struct LagKeeper {
    private(set) var target: Double
    let most: Double
    var recent: [Double] = []
    var started = false
    init(target: Double) { self.target = target; most = target + 0.7 }

    /// Seconds to skip (positive) or to fill with silence (negative); nil means leave it alone.
    mutating func add(_ lag: Double) -> Double? {
        recent.append(lag)
        guard recent.count >= 5 else { return nil }
        let median = recent.sorted()[2]
        recent.removeFirst()
        let off = median - target
        defer { started = true }
        if !started { recent = []; return off > 0.02 ? off : nil }
        if median > most { recent = []; target = most - 0.2; return median - target }
        if off > 0.12 { target = median }
        if off < -0.2 { recent = []; return off }
        return nil
    }
}

/// One value out of the speaker's flat JSON, where numbers are strings too.
func field(_ json: String, _ key: String) -> String? {
    guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return o[key].map { "\($0)" }
}

/// "192.168.0.19%en0" to "192.168.0.19": compared whole, so .19 never lets .198 in.
func plainIP(_ s: String) -> String {
    var h = String(s.prefix { $0 != "%" })
    if h.hasPrefix("::ffff:") { h.removeFirst(7) }
    return h
}
