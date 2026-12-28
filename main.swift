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
    var last: Speaker? {
        guard let n = prefs.string(forKey: "speaker"), let ip = prefs.string(forKey: "ip") else { return speakers.first }
        return speakers.first { $0.name == n } ?? Speaker(name: n, ip: ip)
    }

    func on(_ s: Speaker) {
        off()
        problem = nil
        prefs.set(s.name, forKey: "speaker"); prefs.set(s.ip, forKey: "ip")
        let st = Stream(s, target: delay)
        st.onEnd = { [weak self, weak st] p in
            guard let self, let st, self.stream === st else { return }
            self.stream = nil; self.unlinkVolume(); self.icon()
            if let p { self.problem = p; self.item.button?.performClick(nil) }
        }
        stream = st
        st.start(); linkVolume(s); icon()
    }
    @objc func off() {
        guard let s = stream else { return }
        stream = nil
        s.stop(); unlinkVolume(); icon()
    }
    @objc func toggle() {
        if stream != nil { return off() }
        if let s = last { on(s) } else { problem = "No speaker found yet."; item.button?.performClick(nil) }
    }
    /// Headphones in, screen off: follow the new output without the user doing anything.
    func outputChanged() {
        guard let s = stream?.speaker, defaultOutput() != volumeDevice || volumeDevice == 0 else { return }
        on(s)
    }

    // soundthrow://toggle, on, off: for Alfred, Raycast, Shortcuts, Stream Deck and scripts.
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
    var volumeBlock: AudioObjectPropertyListenerBlock?
    let volumeQueue = DispatchQueue(label: "soundthrow.volume")

    func linkVolume(_ s: Speaker) {
        volumeDevice = defaultOutput()
        let dev = volumeDevice
        guard let old = macVolume(dev) else { return log("this output has no volume control: use the speaker's own") }
        volumeQueue.async {
            var found: Int?
            for _ in 0..<5 where found == nil {   // the first call can fail while macOS asks for network access
                found = field(ask(s.ip, "getPlayerStatus"), "vol").flatMap(Int.init)
                if found == nil { sleep(2) }
            }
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
            }
        }
    }
    func volumeMoved(_ s: Speaker) {
        guard stream != nil, let m = macVolume(volumeDevice) else { return }
        let v = Int((m * 100).rounded())
        guard abs(v - sentVolume) > 1 else { return }   // rounding by the Mac is no key press
        sentVolume = v
        volumeQueue.async { [weak self] in
            // Holding the key queues many steps; only the newest one is worth sending.
            guard DispatchQueue.main.sync(execute: { self?.sentVolume == v && self?.stream != nil }) else { return }
            ask(s.ip, "setPlayerCmd:vol:\(v)")
        }
    }
    func unlinkVolume() {
        if let b = volumeBlock { var a = volumeAddress; AudioObjectRemovePropertyListenerBlock(volumeDevice, &a, .main, b) }
        if let o = oldVolume { setMacVolume(volumeDevice, o) }
        volumeBlock = nil; oldVolume = nil; volumeDevice = 0; sentVolume = -1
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
        if stream?.speaker != s { on(s) }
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
