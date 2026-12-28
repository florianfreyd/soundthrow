// SoundThrow: a menu bar button that sends the Mac's sound to a WiiM or other LinkPlay speaker.
import AppKit
import Carbon.HIToolbox
import CoreAudio
import ServiceManagement

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, NetServiceBrowserDelegate, NetServiceDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let browser = NetServiceBrowser()
    var services: [NetService] = []
    var speakers: [Speaker] = []
    var stream: Stream?
    var problem: String?
    let prefs = UserDefaults.standard
    let delays: [(String, Double)] = [("Lowest (0.1 s)", 0.1), ("Balanced (0.3 s)", 0.3), ("Safest (0.8 s)", 0.8)]
    var delay: Double { prefs.object(forKey: "delay") as? Double ?? 0.3 }

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu(); menu.delegate = self; menu.autoenablesItems = false
        item.menu = menu
        icon()
        browser.delegate = self
        browser.searchForServices(ofType: "_linkplay._tcp.", inDomain: "local.")
        hotKey()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(off), name: NSWorkspace.willSleepNotification, object: nil)
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(systemObject, &a, .main) { [weak self] _, _ in self?.outputChanged() }
    }
    func applicationWillTerminate(_ n: Notification) { off() }

    // MARK: on and off
    /// The speaker the user picked in the menu. Never one that was only found: anything on the network can use any name.
    var last: Speaker? {
        guard let n = prefs.string(forKey: "speaker"), let ip = prefs.string(forKey: "ip"), let pin = pins[n] else { return nil }
        return Speaker(name: n, ip: speakers.first { $0.name == n }?.ip ?? ip, pin: pin)
    }
    var pins: [String: String] { prefs.dictionary(forKey: "pins") as? [String: String] ?? [:] }

    /// A pick in the menu: remember the speaker's key, and ask when it is not the one from last time.
    func trust(_ s: Speaker) {
        DispatchQueue.global().async {
            let pin = fetchPin(s.ip)
            DispatchQueue.main.async { [self] in
                guard let pin else { problem = "\(s.name) did not answer."; item.button?.performClick(nil); return }
                if let old = pins[s.name], old != pin {
                    let a = NSAlert()
                    a.messageText = "Is this really \(s.name)?"
                    a.informativeText = "It shows a different key than last time. That can happen after an update or a reset of the speaker. If you did neither, another device may be using its name."
                    a.addButton(withTitle: "Cancel"); a.addButton(withTitle: "Use It")
                    NSApp.activate(ignoringOtherApps: true)
                    guard a.runModal() == .alertSecondButtonReturn else { return }
                }
                prefs.set(pins.merging([s.name: pin]) { $1 }, forKey: "pins")
                on(Speaker(name: s.name, ip: s.ip, pin: pin))
            }
        }
    }

    func on(_ s: Speaker) {
        off()
        problem = nil
        prefs.set(s.name, forKey: "speaker"); prefs.set(s.ip, forKey: "ip")
        let st = Stream(s, target: delay)
        st.onEnd = { [weak self, weak st] p in
            guard let self, let st, self.stream === st else { return }
            self.stream = nil; self.unwatchRate(); self.unlinkVolume(); self.icon()
            if let p { self.problem = p; self.item.button?.performClick(nil) }
        }
        stream = st
        st.start(); linkVolume(s); watchRate(s); icon()
    }
    @objc func off() {
        guard let s = stream else { return }
        stream = nil
        unwatchRate(); s.stop(); unlinkVolume(); icon()
    }
    @objc func toggle() {
        if stream != nil { return off() }
        if let s = last { on(s) } else { problem = "Pick your speaker here first."; item.button?.performClick(nil) }
    }
    /// Headphones in, screen off: follow the new output without the user doing anything.
    func outputChanged() {
        guard let s = stream?.speaker, defaultOutput() != volumeDevice || volumeDevice == 0 else { return }
        on(s)
    }

    /// Another app changed the output's sample rate: the speaker was told the old one, so start again.
    var rateDevice = AudioObjectID(0), rateBlock: AudioObjectPropertyListenerBlock?
    func watchRate(_ s: Speaker) {
        unwatchRate()
        let dev = defaultOutput(), rateAddress = address(kAudioDevicePropertyNominalSampleRate)
        let before = read(dev, rateAddress, 0.0)
        let b: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.stream?.speaker == s, let now = read(dev, rateAddress, 0.0), now != before else { return }
            log("sample rate is now \(Int(now)) Hz, starting again")
            self.on(s)
        }
        var a = rateAddress
        rateDevice = dev; rateBlock = b
        AudioObjectAddPropertyListenerBlock(dev, &a, .main, b)
    }
    func unwatchRate() {
        if let b = rateBlock { var a = address(kAudioDevicePropertyNominalSampleRate); AudioObjectRemovePropertyListenerBlock(rateDevice, &a, .main, b) }
        rateBlock = nil
    }

    // soundthrow://toggle, on, off: for Alfred, Raycast, Shortcuts, Stream Deck and scripts.
    // A link can only reach the speaker the user picked before; it cannot name another one.
    func application(_ a: NSApplication, open urls: [URL]) {
        for u in urls {
            switch u.host {
            case "toggle": toggle()
            case "on": if stream == nil { toggle() }
            case "off": off()
            default: break
            }
        }
    }

    // MARK: volume keys. The Mac's volume shows the speaker's while the sound is there, and comes back after.
    var volumeDevice = AudioObjectID(0), oldVolume: Float32?, sentVolume = -1
    var volumeBlock: AudioObjectPropertyListenerBlock?, muteBlock: AudioObjectPropertyListenerBlock?
    var oldMute: Bool?, sentMute = false
    let volumeQueue = DispatchQueue(label: "soundthrow.volume")

    func linkVolume(_ s: Speaker) {
        volumeDevice = defaultOutput()
        let dev = volumeDevice
        guard let old = macVolume(dev) else { return log("this output has no volume control: use the speaker's own") }
        volumeQueue.async {
            var found: Int?, speakerMuted = false
            for _ in 0..<5 where found == nil {   // the first call can fail while macOS asks for network access
                let st = ask(s, "getPlayerStatus")
                found = field(st, "vol").flatMap(Int.init); speakerMuted = field(st, "mute") == "1"
                if found == nil { sleep(2) }
            }
            let wasMuted = speakerMuted
            guard let v = found else { return log("the speaker's volume is unknown: volume keys not linked") }
            DispatchQueue.main.async { [self] in
                guard stream?.speaker == s, volumeDevice == dev, volumeBlock == nil else { return }
                log("volume keys linked, speaker at \(v), Mac was at \(Int(old * 100))")
                oldVolume = old; sentVolume = v
                setMacVolume(dev, Float32(v) / 100)
                let b: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.volumeMoved(s) }
                volumeBlock = b
                var a = volumeAddress
                AudioObjectAddPropertyListenerBlock(dev, &a, .main, b)
                if let m = macMuted(dev) {
                    oldMute = m; sentMute = wasMuted
                    setMacMuted(dev, wasMuted)
                    let mb: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.muteMoved(s) }
                    muteBlock = mb
                    var ma = muteAddress
                    AudioObjectAddPropertyListenerBlock(dev, &ma, .main, mb)
                }
            }
        }
    }
    func muteMoved(_ s: Speaker) {
        guard stream != nil, let m = macMuted(volumeDevice), m != sentMute else { return }
        sentMute = m
        volumeQueue.async { ask(s, "setPlayerCmd:mute:\(m ? 1 : 0)") }
    }
    func volumeMoved(_ s: Speaker) {
        guard stream != nil, let m = macVolume(volumeDevice) else { return }
        let v = Int((m * 100).rounded())
        guard abs(v - sentVolume) > 1 else { return }   // rounding by the Mac is no key press
        sentVolume = v
        volumeQueue.async { [weak self] in
            // Holding the key queues many steps; only the newest one is worth sending.
            guard DispatchQueue.main.sync(execute: { self?.sentVolume == v && self?.stream != nil }) else { return }
            ask(s, "setPlayerCmd:vol:\(v)")
        }
    }
    func unlinkVolume() {
        if let b = volumeBlock { var a = volumeAddress; AudioObjectRemovePropertyListenerBlock(volumeDevice, &a, .main, b) }
        if let b = muteBlock { var a = muteAddress; AudioObjectRemovePropertyListenerBlock(volumeDevice, &a, .main, b) }
        if let o = oldVolume { setMacVolume(volumeDevice, o) }
        if let o = oldMute { setMacMuted(volumeDevice, o) }
        muteBlock = nil; oldMute = nil; volumeBlock = nil; oldVolume = nil; volumeDevice = 0; sentVolume = -1
    }

    // MARK: finding speakers
    func netServiceBrowser(_ b: NetServiceBrowser, didFind s: NetService, moreComing: Bool) {
        services.append(s); s.delegate = self; s.resolve(withTimeout: 10)
    }
    func netServiceBrowser(_ b: NetServiceBrowser, didRemove s: NetService, moreComing: Bool) {
        services.removeAll { $0 == s }; speakers.removeAll { $0.name == s.name }
    }
    func netServiceDidResolveAddress(_ s: NetService) {
        for d in s.addresses ?? [] {
            let ip: String? = d.withUnsafeBytes { p in
                guard p.count >= MemoryLayout<sockaddr_in>.size else { return nil }
                let a = p.loadUnaligned(as: sockaddr_in.self)
                return a.sin_family == sa_family_t(AF_INET) ? String(cString: inet_ntoa(a.sin_addr)) : nil
            }
            if let ip {
                speakers.removeAll { $0.name == s.name }
                speakers.append(Speaker(name: s.name, ip: ip)); speakers.sort { $0.name < $1.name }
                return
            }
        }
    }

    // MARK: menu
    func icon() {
        let i = NSImage(systemSymbolName: stream == nil ? "hifispeaker" : "hifispeaker.fill", accessibilityDescription: "SoundThrow")
        i?.isTemplate = true
        item.button?.image = i
        item.button?.toolTip = stream.map { "Sound is on \($0.speaker.name)" } ?? "Sound is on this Mac"
    }
    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        func add(_ t: String, _ a: Selector?, on: Bool = false, _ obj: Any? = nil, to menu: NSMenu? = nil) {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: "")
            i.target = self; i.isEnabled = a != nil; i.state = on ? .on : .off; i.representedObject = obj
            (menu ?? m).addItem(i)
        }
        if let p = problem { add(p, nil); m.addItem(.separator()) }
        add("This Mac", #selector(off), on: stream == nil)
        var shown = speakers
        if let s = stream?.speaker, !shown.contains(where: { $0.name == s.name }) { shown.append(s) }
        for s in shown { add(s.name, #selector(pick(_:)), on: stream?.speaker.name == s.name, s.name) }
        if shown.isEmpty { add("Looking for speakers…", nil) }
        m.addItem(.separator())
        if let s = stream, !s.heardSound { add("Silent? Allow System Audio Recording…", #selector(privacy)) }
        let sub = NSMenu(); sub.autoenablesItems = false
        for (t, v) in delays { add(t, #selector(setDelay(_:)), on: v == delay, v, to: sub) }
        let d = NSMenuItem(title: "Delay", action: nil, keyEquivalent: ""); d.submenu = sub; m.addItem(d)
        add("Shortcut ⌃⌥⌘S", #selector(flipHotKey), on: prefs.object(forKey: "hotkey") as? Bool ?? true)
        add("Open at Login", #selector(flipLogin), on: SMAppService.mainApp.status == .enabled)
        m.addItem(.separator())
        add("Quit SoundThrow", #selector(quit))
    }
    @objc func pick(_ i: NSMenuItem) {
        guard let n = i.representedObject as? String, let s = speakers.first(where: { $0.name == n }) else { return }
        if stream?.speaker.name != s.name || stream?.speaker.ip != s.ip { trust(s) }
    }
    @objc func setDelay(_ i: NSMenuItem) {
        prefs.set(i.representedObject as? Double, forKey: "delay")
        if let s = stream?.speaker { on(s) }
    }
    @objc func privacy() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
    @objc func flipLogin() {
        do { if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() } }
        catch { problem = error.localizedDescription }
    }
    @objc func quit() { NSApp.terminate(nil) }

    // MARK: shortcut, works in every app and needs no permission
    var hot: EventHotKeyRef?
    func hotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in DispatchQueue.main.async { app.toggle() }; return noErr }, 1, &spec, nil, nil)
        if prefs.object(forKey: "hotkey") as? Bool ?? true { registerHotKey() }
    }
    func registerHotKey() {
        RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(controlKey | optionKey | cmdKey), EventHotKeyID(signature: 0x53544852, id: 1), GetApplicationEventTarget(), 0, &hot)
    }
    @objc func flipHotKey() {
        if let h = hot { UnregisterEventHotKey(h); hot = nil; prefs.set(false, forKey: "hotkey") } else { registerHotKey(); prefs.set(true, forKey: "hotkey") }
    }
}

let app = App()
NSApplication.shared.delegate = app
NSApplication.shared.setActivationPolicy(.accessory)
let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
signal(SIGTERM, SIG_IGN)
sigterm.setEventHandler { NSApp.terminate(nil) }
sigterm.resume()
NSApplication.shared.run()
