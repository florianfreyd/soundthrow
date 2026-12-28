// Captures the Mac's sound and serves it to one speaker as an endless WAV.
import AppKit
import AudioToolbox
import CoreAudio
import Network

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SoundThrow.log")
let logFile: FileHandle? = {
    FileManager.default.createFile(atPath: logURL.path, contents: nil)
    return try? FileHandle(forWritingTo: logURL)
}()
func log(_ s: String) { logFile?.write("\(Date()) \(s)\n".data(using: .utf8)!) }

struct Speaker: Equatable { var name: String; var ip: String; var pin = "" }

/// One command to a LinkPlay speaker. These speakers sign their own certificate, so no authority can vouch for it (-k).
/// Instead the key must be the one seen when the user picked this speaker; curl refuses any other.
@discardableResult func ask(_ s: Speaker, _ cmd: String) -> String {
    guard s.pin.hasPrefix("sha256//") else { return "" }
    return run("/usr/bin/curl", ["-sk", "-m", "4", "--pinnedpubkey", s.pin, "https://\(s.ip)/httpapi.asp?command=\(cmd)"])
}

/// The fingerprint of the key a speaker shows, in curl's format. nil when it does not answer.
func fetchPin(_ ip: String) -> String? {
    let script = """
    set -o pipefail
    /usr/bin/perl -e 'alarm 5; exec @ARGV' /usr/bin/openssl s_client -connect "$1:443" </dev/null 2>/dev/null | /usr/bin/openssl x509 -pubkey -noout \
      | /usr/bin/openssl pkey -pubin -outform der | /usr/bin/openssl dgst -sha256 -binary | /usr/bin/base64
    """
    let h = run("/bin/bash", ["-c", script, "pin", ip]).trimmingCharacters(in: .whitespacesAndNewlines)
    // The second value is the fingerprint of nothing at all.
    return h.count == 44 && h != "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=" ? "sha256//" + h : nil
}

func run(_ tool: String, _ args: [String]) -> String {
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let d = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: d, encoding: .utf8) ?? ""
}

/// This Mac's address on the network the speaker is on.
func localIP(towards ip: String) -> String {
    let s = socket(AF_INET, SOCK_DGRAM, 0); defer { close(s) }
    var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = UInt16(9).bigEndian
    inet_pton(AF_INET, ip, &a.sin_addr)
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = connect(s, $0, len); _ = getsockname(s, $0, &len) } }
    return String(cString: inet_ntoa(a.sin_addr))
}

// MARK: Core Audio helpers
let systemObject = AudioObjectID(kAudioObjectSystemObject)
func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
func read<T>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
    var a = addr, v = initial, n = UInt32(MemoryLayout<T>.size)
    return withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id, &a, 0, nil, &n, $0) } == noErr ? v : nil
}
func defaultOutput() -> AudioObjectID { read(systemObject, address(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0)) ?? 0 }
func deviceUID(_ d: AudioObjectID) -> String? {
    var a = address(kAudioDevicePropertyDeviceUID), v: Unmanaged<CFString>?, n = UInt32(MemoryLayout<CFString?>.size)
    guard AudioObjectGetPropertyData(d, &a, 0, nil, &n, &v) == noErr else { return nil }
    return v?.takeRetainedValue() as String?
}
let volumeAddress = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
func macVolume(_ d: AudioObjectID) -> Float32? { read(d, volumeAddress, Float32(0)) }
let muteAddress = address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
func macMuted(_ d: AudioObjectID) -> Bool? { read(d, muteAddress, UInt32(0)).map { $0 != 0 } }
func setMacMuted(_ d: AudioObjectID, _ on: Bool) {
    var a = muteAddress, x: UInt32 = on ? 1 : 0
    AudioObjectSetPropertyData(d, &a, 0, nil, 4, &x)
}
func setMacVolume(_ d: AudioObjectID, _ v: Float32) {
    var a = volumeAddress, x = max(0, min(1, v))
    AudioObjectSetPropertyData(d, &a, 0, nil, 4, &x)
}

/// One session: from "throw the sound" to "bring it back".
final class Stream {
    let speaker: Speaker
    var onEnd: ((String?) -> Void)?   // called once on the main thread; text = what went wrong
    private let q = DispatchQueue(label: "soundthrow.audio", qos: .userInteractive)
    private let control = DispatchQueue(label: "soundthrow.control")
    private let path = "/" + UUID().uuidString + ".wav"
    private var tap = AudioObjectID(0), agg = AudioObjectID(0), proc: AudioDeviceIOProcID?
    private var output = AudioObjectID(0), rate = 48000.0
    private var listener: NWListener?
    private var conn: NWConnection?
    private var sent = 0, pending = 0, skip = 0, dropped = 0, peak: Float = 0
    private var ended = false
    private let firstTarget: Double
    private var keeper: LagKeeper
    private var timer: DispatchSourceTimer?
    private(set) var heardSound = false

    init(_ s: Speaker, target: Double) { speaker = s; firstTarget = target; keeper = LagKeeper(target: target) }
    private var bytesPerSec: Double { rate * 6 }

    func start() {
        q.async { [self] in
            if let e = capture() { return end(e) }
            serve()
        }
        q.asyncAfter(deadline: .now() + 20) { [weak self] in
            if let s = self, !s.ended, s.sent == 0 { s.end("\(s.speaker.name) did not pick up the sound. Is the Mac's firewall blocking SoundThrow?") }
        }
    }

    func stop() { q.sync { end(nil, tellSpeaker: true) } }

    private func capture() -> String? {
        output = defaultOutput()
        guard let uid = deviceUID(output) else { return "The Mac has no sound output." }
        let d = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        d.name = "SoundThrow"; d.isPrivate = true; d.muteBehavior = .mutedWhenTapped
        guard AudioHardwareCreateProcessTap(d, &tap) == noErr else { return "macOS did not allow the sound capture. Check Privacy & Security, System Audio Recording." }
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SoundThrow", kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: d.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg) == noErr else { return "Could not set up the sound capture." }
        // The samples arrive at the aggregate's rate, which can differ from the tap's own format.
        guard let r = read(agg, address(kAudioDevicePropertyNominalSampleRate), 0.0), r > 0 else { return "Could not read the sample rate." }
        rate = r
        guard AudioDeviceCreateIOProcIDWithBlock(&proc, agg, q, { [weak self] _, input, _, _, _ in
            guard let self, let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)).last,
                  b.mNumberChannels == 2, let p = b.mData?.assumingMemoryBound(to: Float32.self) else { return }
            let (data, pk) = pcm24(p, count: Int(b.mDataByteSize) / 4)
            if pk > 0 { self.peak = max(self.peak, pk); self.heardSound = true }
            self.push(data)
        }) == noErr, AudioDeviceStart(agg, proc) == noErr else { return "Could not start the sound capture." }
        log("capture \(Int(rate)) Hz to \(speaker.name)")
        return nil
    }

    private func push(_ d: Data) {
        guard let c = conn else { return }
        if skip > 0 { skip -= d.count; return }
        if Double(pending) > bytesPerSec { dropped += d.count; return }   // the network has been stuck for 1 s
        pending += d.count; sent += d.count
        c.send(content: d, completion: .contentProcessed { [weak self] _ in self?.pending -= d.count })
    }

    private func serve() {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        guard let l = try? NWListener(using: NWParameters(tls: nil, tcp: tcp)) else { return end("Could not open a network port.") }
        listener = l
        l.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            if case .ready = st, let port = l.port { self.play(port.rawValue) }
            if case .failed(let e) = st { self.end("Network error: \(e.localizedDescription)") }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: q)
    }

    private func play(_ port: UInt16) {
        let url = "http://\(localIP(towards: speaker.ip)):\(port)\(path)"
        control.async { [self] in
            let r = ask(speaker, "setPlayerCmd:play:\(url)")
            log("play: \(r)")
            q.async { [self] in
                if r != "OK" { return end("\(speaker.name) did not answer.") }
                if timer == nil { watchLag() }
            }
        }
    }

    private func accept(_ c: NWConnection) {
        // Only the chosen speaker may listen, and only with the secret path.
        guard case .hostPort(let h, _) = c.endpoint, plainIP("\(h)") == speaker.ip else { c.cancel(); return }
        c.stateUpdateHandler = { [weak self, weak c] st in
            switch st { case .failed, .cancelled: if let c { self?.gone(c) }; default: break }
        }
        c.start(queue: q)
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] d, _, _, _ in
            guard let self else { return }
            let req = String(data: d ?? Data(), encoding: .utf8) ?? ""
            let get = req.hasPrefix("GET \(self.path) ")
            guard get || req.hasPrefix("HEAD \(self.path) ") else { c.cancel(); return }
            var head = Data("HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nCache-Control: no-store\r\nAccept-Ranges: none\r\nConnection: close\r\n\r\n".utf8)
            if get { head.append(wavHeader(rate: self.rate)) }
            c.send(content: head, completion: .contentProcessed { [weak self] _ in
                guard let self, get else { c.cancel(); return }
                let old = self.conn
                self.conn = c; self.sent = 0; self.pending = 0; self.skip = 0
                old?.cancel()
            })
            self.waitForClose(c)
        }
    }
    private func waitForClose(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, done, err in
            if done || err != nil { c.cancel() } else { self?.waitForClose(c) }
        }
    }

    private func gone(_ c: NWConnection) {
        guard !ended, conn === c else { return }
        conn = nil
        log("speaker closed the stream after \(sent) bytes")
        // A WAV holds 4 GB, about 4 hours. After that, start a new one.
        if sent > 4_000_000_000, let p = listener?.port { keeper = LagKeeper(target: firstTarget); sent = 0; return play(p.rawValue) }
        // Otherwise another source took over: give the Mac its sound back.
        q.asyncAfter(deadline: .now() + 3) { [weak self] in if let s = self, s.conn == nil { s.end(nil) } }
    }

    private func watchLag() {
        let t = DispatchSource.makeTimerSource(queue: control)
        var ticks = 0, slowUntil = Date.distantPast
        t.schedule(deadline: .now() + 1, repeating: 0.4)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            ticks += 1
            if self.keeper.started, ticks % 12 != 0 { return }   // every 0.4 s at first, then every 5 s
            guard Date() > slowUntil else { return }
            let st = ask(self.speaker, "getPlayerStatus")
            guard field(st, "status") == "play", let ms = field(st, "curpos").flatMap(Double.init), ms > 1000 else { return }
            self.q.async {
                guard self.sent > 0 else { return }
                let lag = Double(self.sent) / self.bytesPerSec - ms / 1000
                if ticks % 60 == 0 { log(String(format: "lag %.2f s (keeping %.2f), played %.0f s, dropped %d, peak %.2f", lag, self.keeper.target, ms / 1000, self.dropped, self.peak)); self.peak = 0 }
                guard lag > -1, lag < 10, let off = self.keeper.add(lag) else { return }
                log(String(format: "lag %.2f s, correcting by %.2f s", lag, off))
                let bytes = Int(abs(off) * self.rate) * 6
                if off > 0 { self.skip = bytes } else { self.push(Data(count: bytes)) }
                slowUntil = Date().addingTimeInterval(abs(off) + 1)
            }
        }
        timer = t
        t.resume()
    }

    private func end(_ problem: String?, tellSpeaker: Bool = false) {
        guard !ended else { return }
        ended = true
        timer?.cancel()
        if let p = proc { AudioDeviceStop(agg, p); AudioDeviceDestroyIOProcID(agg, p) }
        if agg != 0 { AudioHardwareDestroyAggregateDevice(agg) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        if tellSpeaker { ask(speaker, "setPlayerCmd:stop") }
        conn?.cancel(); listener?.cancel()
        log("ended" + (problem.map { ": " + $0 } ?? ""))
        DispatchQueue.main.async { self.onEnd?(problem) }
    }
}
