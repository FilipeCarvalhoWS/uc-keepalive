// UC Keepalive — keeps Universal Control's proximity check alive on this Mac.
//
//  1. Keeps the Bluetooth radio in continuous scanning (with duplicates), so this Mac
//     hears the other Mac's "still here" adverts more reliably.
//  2. Watches Universal Control's proximity log and records every time the peer Mac
//     drops off the "Nearby" list. Optionally restarts Universal Control after a drop.
//
// Lives in the menu bar. The antenna turns orange while the peer is missing, and the
// drop count shows next to it. Click it for Open Log, Restart Universal
// Control Now, Auto-restart on Drop, Open at Login, Reset Drop Count, About and Quit.

import AppKit
import CoreBluetooth
import ServiceManagement

// MARK: - Settings & logging

let defaults = UserDefaults.standard
// The other Mac's Universal Control ID (8 hex characters). Detected automatically from the
// first Universal Control connection; pin one with: defaults write local.uc-keepalive peer XXXXXXXX
let pinnedPeer = defaults.string(forKey: "peer")
let graceSeconds = 3.0
let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/uc-keepalive.log")

let timeFormat: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func say(_ message: String) {
    let line = "[\(timeFormat.string(from: Date()))] \(message)\n"
    if let handle = try? FileHandle(forWritingTo: logURL) {
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    } else {
        try? Data(line.utf8).write(to: logURL)
    }
}

// MARK: - Continuous Bluetooth scan

final class Scanner: NSObject, CBCentralManagerDelegate {
    private var central: CBCentralManager!

    func start() { central = CBCentralManager(delegate: self, queue: .main) }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            central.scanForPeripherals(withServices: nil,
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            say("Bluetooth scan running")
        case .unauthorized:
            say("Bluetooth access denied: allow UC Keepalive under System Settings → Privacy & Security → Bluetooth")
        default:
            say("Bluetooth state \(central.state.rawValue), waiting for it to turn on")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        // Results are ignored: the point is keeping the radio listening.
    }
}

// MARK: - Proximity watchdog

final class Watchdog {
    var onChange: () -> Void = {}
    private(set) var peerNearby = true
    private(set) var drops = 0
    private(set) var restarts = 0
    var autoRestart: Bool {
        get { defaults.bool(forKey: "autoRestart") }
        set { defaults.set(newValue, forKey: "autoRestart"); say("Auto-restart on drop: \(newValue ? "on" : "off")") }
    }
    private(set) var peerID: String? = pinnedPeer ?? defaults.string(forKey: "lastPeer")
    private var dropTime: Date?
    private let stream = Process()

    func start() {
        stream.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        stream.arguments = ["stream", "--style", "compact", "--predicate",
                            "process == \"UniversalControl\" AND category IN {\"PROX\", \"CONN\"}"]
        let pipe = Pipe()
        stream.standardOutput = pipe
        var buffer = ""
        pipe.fileHandleForReading.readabilityHandler = { handle in
            guard let chunk = String(data: handle.availableData, encoding: .utf8), !chunk.isEmpty else { return }
            buffer += chunk
            while let newline = buffer.firstIndex(of: "\n") {
                let line = String(buffer[..<newline])
                buffer.removeSubrange(...newline)
                DispatchQueue.main.async { self.handle(line) }
            }
        }
        do { try stream.run() } catch { say("Could not start log stream: \(error)") }
        say("Watching \(peerID ?? "for the first Universal Control connection") (auto-restart \(autoRestart ? "on" : "off"))")
    }

    func stop() { if stream.isRunning { stream.terminate() } }

    func resetCount() { drops = 0; restarts = 0; say("Drop count reset"); onChange() }

    func restartUniversalControl(reason: String) {
        restarts += 1
        say("🔁 Restarting Universal Control (\(reason), restart #\(restarts))")
        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        kill.arguments = ["UniversalControl"]  // macOS relaunches it automatically
        try? kill.run()
        onChange()
    }

    private func handle(_ line: String) {
        // "…[com.apple.universalcontrol:CONN] IDS 1A2B3C4D: Connected" → that's our peer.
        if line.contains("universalcontrol:CONN]"), line.hasSuffix(": Connected"),
           let ids = line.range(of: "IDS ") {
            let id = String(line[ids.upperBound...].prefix(8))
            if pinnedPeer == nil, id != peerID, id.allSatisfy(\.isHexDigit) {
                peerID = id
                peerNearby = true
                defaults.set(id, forKey: "lastPeer")
                say("Other Mac detected: \(id)")
                onChange()
            }
            return
        }
        guard let peerID, let range = line.range(of: "Nearby: [") else { return }
        let nearby = line[range.upperBound...].prefix { $0 != "]" }.contains(peerID)

        if nearby && !peerNearby {
            let gap = dropTime.map { String(format: "%.1fs", Date().timeIntervalSince($0)) } ?? "?"
            say("✅ \(peerID) back after \(gap)  (drops: \(drops), restarts: \(restarts))")
            dropTime = nil
        } else if !nearby && peerNearby {
            drops += 1
            dropTime = Date()
            say("⚠️  \(peerID) dropped off the Nearby list (drop #\(drops))")
            if autoRestart {
                let thisDrop = drops
                DispatchQueue.main.asyncAfter(deadline: .now() + graceSeconds) {
                    if !self.peerNearby && self.drops == thisDrop {
                        self.restartUniversalControl(reason: "peer missing \(Int(graceSeconds))s")
                    }
                }
            }
        }
        peerNearby = nearby
        onChange()
    }
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let scanner = Scanner()
    let watchdog = Watchdog()
    var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        say("UC Keepalive started")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self            // rebuilt each time it opens, so counts are current
        statusItem.menu = menu
        watchdog.onChange = { [weak self] in self?.refreshIcon() }
        scanner.start()
        watchdog.start()
        refreshIcon()
        // First launch: turn on Open at Login once. After that the menu toggle decides.
        if !defaults.bool(forKey: "loginItemConfigured") {
            defaults.set(true, forKey: "loginItemConfigured")
            setOpenAtLogin(true)
        }
    }

    var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            say("Open at Login: \(on ? "on" : "off")")
        } catch {
            say("Could not turn Open at Login \(on ? "on" : "off"): \(error.localizedDescription)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        watchdog.stop()
        say("UC Keepalive stopped")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(label(watchdog.peerNearby ? "Other Mac nearby" : "Other Mac missing"))
        menu.addItem(label("Drops: \(watchdog.drops)   Restarts: \(watchdog.restarts)"))
        menu.addItem(.separator())
        menu.addItem(item("Open Log", #selector(openLog)))
        menu.addItem(item("Restart Universal Control Now", #selector(restartNow)))
        let auto = item("Auto-restart on Drop", #selector(toggleAutoRestart))
        auto.state = watchdog.autoRestart ? .on : .off
        menu.addItem(auto)
        let login = item("Open at Login", #selector(toggleOpenAtLogin))
        login.state = opensAtLogin ? .on : .off
        menu.addItem(login)
        menu.addItem(item("Reset Drop Count", #selector(resetCount)))
        menu.addItem(.separator())
        menu.addItem(item("About UC Keepalive", #selector(showAbout)))
        menu.addItem(item("Quit UC Keepalive", #selector(quit), key: "q"))
    }

    private func label(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc func openLog() { NSWorkspace.shared.open(logURL) }   // opens in Console
    @objc func restartNow() { watchdog.restartUniversalControl(reason: "manual") }
    @objc func toggleAutoRestart() { watchdog.autoRestart.toggle() }
    @objc func resetCount() { watchdog.resetCount() }
    @objc func toggleOpenAtLogin() { setOpenAtLogin(!opensAtLogin) }
    @objc func quit() { NSApp.terminate(nil) }

    // Standard macOS About window, with credits.
    @objc func showAbout() {
        let body = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        func text(_ s: String, link: String? = nil, bold: Bool = false) -> NSAttributedString {
            var attrs: [NSAttributedString.Key: Any] = [
                .font: bold ? NSFont.boldSystemFont(ofSize: body.pointSize) : body,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: centered,
            ]
            if let link { attrs[.link] = URL(string: link) }
            return NSAttributedString(string: s, attributes: attrs)
        }
        let credits = NSMutableAttributedString()
        credits.append(text("Keeps Universal Control from dropping every couple of minutes.\n\n"))
        credits.append(text("Created by "))
        credits.append(text("Filipe Carvalho", bold: true))
        credits.append(text("\n"))
        credits.append(text("github.com/FilipeCarvalhoWS/uc-keepalive",
                            link: "https://github.com/FilipeCarvalhoWS/uc-keepalive"))

        NSApp.activate(ignoringOtherApps: true)   // menu bar apps aren't frontmost by default
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: credits,
            .applicationIcon: AppDelegate.aboutIcon(),
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "© 2026 Filipe Carvalho · MIT License",
        ])
    }

    static func aboutIcon() -> NSImage {
        NSImage(size: NSSize(width: 256, height: 256), flipped: false) { rect in
            NSColor(white: 0.14, alpha: 1).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 16, dy: 16), xRadius: 48, yRadius: 48).fill()
            let config = NSImage.SymbolConfiguration(pointSize: 120, weight: .semibold)
                .applying(.init(paletteColors: [.systemGreen]))
            if let symbol = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right",
                                    accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                let s = symbol.size
                symbol.draw(in: NSRect(x: (rect.width - s.width) / 2, y: (rect.height - s.height) / 2,
                                       width: s.width, height: s.height))
            }
            return true
        }
    }

    // Antenna symbol: normal (follows the menu bar's colour) while the peer is nearby,
    // orange while it's missing. The drop count sits next to it once there is one.
    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        let symbol = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right",
                             accessibilityDescription: "UC Keepalive")
        if watchdog.peerNearby {
            symbol?.isTemplate = true
            button.image = symbol
        } else {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
            let tinted = symbol?.withSymbolConfiguration(config)
            tinted?.isTemplate = false
            button.image = tinted
        }
        button.imagePosition = .imageLeading
        button.title = watchdog.drops > 0 ? " \(watchdog.drops)" : ""
        button.toolTip = watchdog.peerNearby ? "Other Mac nearby" : "Other Mac missing"
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
