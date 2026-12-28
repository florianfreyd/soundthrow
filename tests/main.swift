import Foundation

var failed = 0
func expect(_ ok: Bool, _ what: String) { print((ok ? "ok    " : "FAIL  ") + what); if !ok { failed += 1 } }

let s: [Float32] = [0, 1, -1, 0.5, 2, .nan]
let (d, peak) = pcm24(s, count: s.count)
expect(d.count == 18, "3 bytes per sample")
expect([UInt8](d[0..<9]) == [0, 0, 0, 0xFF, 0xFF, 0x7F, 0x01, 0x00, 0x80], "silence, full up, full down")
expect([UInt8](d[12..<15]) == [0xFF, 0xFF, 0x7F], "too loud is clipped, never wrapped")
expect([UInt8](d[15..<18]) == [0, 0, 0], "a broken sample becomes silence")
expect(peak == 1, "peak")

let h = [UInt8](wavHeader(rate: 44100))
expect(h.count == 44, "header is 44 bytes")
expect(h[24...27].elementsEqual([0x44, 0xAC, 0, 0]), "header says 44100")
expect(h[34] == 24 && h[32] == 6 && h[22] == 2, "header says 24-bit stereo")

var k = LagKeeper(target: 0.3), cuts: [Double] = []
for _ in 0..<5 { if let c = k.add(1.5) { cuts.append(c) } }
expect(cuts.count == 1 && abs(cuts[0] - 1.2) < 1e-9, "the spare buffer is cut once")
cuts = []
for i in 0..<200 { if let c = k.add(0.3 + (i % 2 == 0 ? 0.06 : -0.06)) { cuts.append(c) } }
expect(cuts.isEmpty, "normal jitter is left alone")
if k.add(2.0) != nil { cuts.append(1) }
for _ in 0..<5 { if let c = k.add(0.3) { cuts.append(c) } }
expect(cuts.isEmpty, "one odd reading is ignored")
for _ in 0..<9 { if let c = k.add(0.6) { cuts.append(c) } }
expect(cuts.isEmpty && abs(k.target - 0.6) < 1e-9, "after a dropout the longer lag is kept, with no second cut")
for _ in 0..<9 { if let c = k.add(1.4) { cuts.append(c); break } }
expect(cuts.count == 1 && abs(cuts[0] - 0.6) < 1e-9, "a lag that grows too long is cut")
cuts = []
for _ in 0..<8 { if let c = k.add(0.05) { cuts.append(c); break } }
expect(cuts.first.map { $0 < 0 } == true, "slow drift down is filled")

expect(field(#"{"vol":"45","status":"play"}"#, "vol") == "45", "speaker answer is read")
expect(field("unknown command", "vol") == nil, "a non-JSON answer is no value")
expect(plainIP("192.168.0.19%en0") == "192.168.0.19" && plainIP("::ffff:10.0.0.2") == "10.0.0.2", "addresses")
print(failed == 0 ? "all passed" : "\(failed) failed")
exit(failed == 0 ? 0 : 1)
