// UC Keepalive — keeps Universal Control's proximity check alive on this Mac.
//
//  1. Keeps the Bluetooth radio in continuous scanning (with duplicates), so this Mac
//     hears the other Mac's "still here" adverts more reliably.
//  2. Watches Universal Control's log and records every time the other Mac is lost:
//     it drops off the "Nearby" list, or the session ends while it's still nearby.
//     Optionally restarts Universal Control until it's back.
//  3. Notices when the peer-to-peer Wi-Fi link to the other Mac stops answering while it's
//     still nearby (the input link failed, not the proximity check), and can restart
//     Wi-Fi to rebuild that link.
//
// Test the detection against a saved log (nothing is restarted):
//   /usr/bin/log show --last 10h --style compact \
//     --predicate 'process == "UniversalControl" AND category IN {"PROX","CONN","PEER"}' > uc.log
//   "UC Keepalive.app/Contents/MacOS/uc-keepalive" --replay uc.log
//
// Lives in the menu bar. The antenna turns orange while the other Mac is lost, and the
// drop count shows next to it. Click it for Open Log, Restart Universal Control Now,
// Restart Wi-Fi Now, the automatic options, Open at Login, Reset Drop Count, About and Quit.

import AppKit
import CoreBluetooth
import Security
import ServiceManagement

// MARK: - Settings & logging

let defaults = UserDefaults.standard
// The other Mac's Universal Control ID (8 hex characters). Detected automatically from the
// first Universal Control connection; pin one with: defaults write local.uc-keepalive peer XXXXXXXX
let pinnedPeer = defaults.string(forKey: "peer")
let graceSeconds = 3.0
let ucPredicate = "process == \"UniversalControl\" AND category IN {\"PROX\", \"CONN\", \"PEER\"}"
let linkFailedProblem = "Wi-Fi link failed (the other Mac stopped answering)"
let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/uc-keepalive.log")

let timeFormat: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

var replayMode = false

func say(_ message: String) {
    let line = "[\(timeFormat.string(from: Date()))] \(message)\n"
    if replayMode { print(message); return }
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

// MARK: - Watchdog

// Universal Control can fail in two ways, and both are watched:
//  - proximity: the other Mac drops off the "Nearby" list (PROX log), and
//  - session:   the connection to it ends while it's still nearby (CONN log, e.g.
//               "Disconnected (connectionControllerPeerCoordinatorDeactivated)").
// The other Mac counts as working only while it is nearby AND the session is connected.
// During an outage, "Response Failed" on a connect request (PEER log) while the other Mac
// is still nearby means the peer-to-peer Wi-Fi link is what broke. Restarting Universal
// Control doesn't fix that; restarting Wi-Fi rebuilds the link.
final class Watchdog {
    var onChange: () -> Void = {}
    private(set) var peerNearby = true
    private(set) var sessionUp = true
    private(set) var lastProblem = ""
    private var lastSessionProblem: String?
    private(set) var drops = 0
    private(set) var restarts = 0
    private(set) var wifiRestarts = 0
    private var lastWiFiRestart: Date?
    private var wifiRestartsThisOutage = 0
    var healthy: Bool { peerNearby && sessionUp }
    var autoRestart: Bool {
        get { defaults.bool(forKey: "autoRestart") }
        set {
            defaults.set(newValue, forKey: "autoRestart")
            say("Auto-restart on drop: \(newValue ? "on" : "off")")
            if newValue && !healthy { scheduleRecovery(after: graceSeconds) }
        }
    }
    var autoRestartWiFi: Bool {
        get { defaults.bool(forKey: "autoRestartWiFi") }
        set {
            defaults.set(newValue, forKey: "autoRestartWiFi")
            say("Auto-restart Wi-Fi on link failure: \(newValue ? "on" : "off")")
            if newValue && !healthy && lastProblem == linkFailedProblem { maybeRestartWiFi() }
        }
    }
    private(set) var peerID: String? = pinnedPeer ?? defaults.string(forKey: "lastPeer")
    private var dropTime: Date?
    private var outage = 0                  // increments with every new outage
    private var retryDelay = 30.0           // backoff between automatic restarts in one outage
    private var catchingUp = false          // replaying recent history at startup: track state only
    private let stream = Process()

    // Read the last few minutes of the log first, so an outage that began before launch
    // (or before a restart of this app) is noticed straight away.
    func start() {
        DispatchQueue.global().async {
            let history = Process()
            history.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            history.arguments = ["show", "--last", "10m", "--style", "compact", "--predicate", ucPredicate]
            let pipe = Pipe()
            history.standardOutput = pipe
            try? history.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            history.waitUntilExit()
            let lines = String(data: data, encoding: .utf8)?.split(separator: "\n").map(String.init) ?? []
            DispatchQueue.main.async {
                self.catchingUp = true
                lines.forEach(self.handle)
                self.catchingUp = false
                if !self.healthy, let peerID = self.peerID {
                    self.drops += 1
                    self.outage += 1
                    self.dropTime = Date()
                    self.retryDelay = 30
                    self.wifiRestartsThisOutage = 0
                    say("⚠️  \(peerID) already lost at startup: \(self.lastProblem) (drop #\(self.drops))")
                    if self.autoRestart { self.scheduleRecovery(after: graceSeconds) }
                    if self.lastProblem == linkFailedProblem { self.maybeRestartWiFi() }
                }
                self.onChange()
                self.startStream()
            }
        }
    }

    private func startStream() {
        stream.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        stream.arguments = ["stream", "--style", "compact", "--predicate", ucPredicate]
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
        say("Watching \(peerID ?? "for the first Universal Control connection") (auto-restart \(autoRestart ? "on" : "off"), Wi-Fi auto-restart \(autoRestartWiFi ? "on" : "off"))")
    }

    func stop() { if stream.isRunning { stream.terminate() } }

    func resetCount() { drops = 0; restarts = 0; wifiRestarts = 0; say("Drop count reset"); onChange() }

    // Universal Control runs as the launchd agent "com.apple.ensemble" with EnableTransactions,
    // so a plain `killall` (SIGTERM) runs its exit handler but the process doesn't quit.
    // Ask launchd to restart the job instead; fall back to a forced kill, which launchd
    // relaunches on demand. The log records whether a new process actually started.
    func restartUniversalControl(reason: String) {
        restarts += 1
        say("🔁 Restarting Universal Control (\(reason), restart #\(restarts))")
        if replayMode { onChange(); return }
        let before = Self.universalControlPID()
        let job = "gui/\(getuid())/com.apple.ensemble"
        if Self.run("/bin/launchctl", ["kickstart", "-k", job]) != 0 {
            say("   launchctl kickstart failed; forcing Universal Control to quit")
            _ = Self.run("/usr/bin/killall", ["-KILL", "UniversalControl"])
            _ = Self.run("/bin/launchctl", ["kickstart", job])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            let after = Self.universalControlPID()
            if let after, after != before {
                say("   Universal Control restarted (pid \(before.map(String.init) ?? "?") → \(after))")
            } else {
                say("   ⚠️  Universal Control did not restart (pid \(after.map(String.init) ?? "none"))")
            }
        }
        onChange()
    }

    // Turns Wi-Fi off and on again, which rebuilds the peer-to-peer (AWDL) link Universal
    // Control sends input over. No root needed for an admin user. Runs off the main thread.
    func restartWiFi(reason: String) {
        wifiRestarts += 1
        wifiRestartsThisOutage += 1
        lastWiFiRestart = Date()
        say("📶 Restarting Wi-Fi (\(reason), Wi-Fi restart #\(wifiRestarts))")
        onChange()
        if replayMode { return }
        DispatchQueue.global().async {
            guard let device = Self.wifiDevice() else {
                say("   ⚠️  No Wi-Fi interface found"); return
            }
            let off = Self.run("/usr/sbin/networksetup", ["-setairportpower", device, "off"])
            Thread.sleep(forTimeInterval: 3)
            let on = Self.run("/usr/sbin/networksetup", ["-setairportpower", device, "on"])
            if off == 0 && on == 0 {
                say("   Wi-Fi on \(device) turned off and on again")
            } else {
                say("   ⚠️  Could not restart Wi-Fi on \(device) (networksetup exit \(off), \(on))")
            }
        }
    }

    // Automatic Wi-Fi restarts: at most 3 per outage, at least 2 minutes apart.
    private func maybeRestartWiFi() {
        guard autoRestartWiFi, wifiRestartsThisOutage < 3 else { return }
        if let last = lastWiFiRestart, Date().timeIntervalSince(last) < 120 { return }
        restartWiFi(reason: "link failure")
    }

    // "Hardware Port: Wi-Fi\nDevice: en0" in `networksetup -listallhardwareports`
    static func wifiDevice() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = ["-listallhardwareports"]
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return nil }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        let lines = out.split(separator: "\n")
        guard let i = lines.firstIndex(where: { $0.contains("Wi-Fi") || $0.contains("AirPort") }),
              i + 1 < lines.count, lines[i + 1].hasPrefix("Device: ") else { return nil }
        return String(lines[i + 1].dropFirst("Device: ".count))
    }

    @discardableResult
    static func run(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }

    static func universalControlPID() -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-x", "UniversalControl"]
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return out.split(separator: "\n").first.flatMap { Int32($0) }
    }

    func handle(_ line: String) {
        if line.contains("universalcontrol:CONN]") {
            handleConnection(line)
        } else if line.contains("universalcontrol:PEER]") {
            handleLinkFailure(line)
        } else if let range = line.range(of: "Nearby: [") {
            guard let peerID else { return }
            let nearby = line[range.upperBound...].prefix { $0 != "]" }.contains(peerID)
            // Back on the Nearby list but still no session: keep the session problem as the reason.
            let problem = nearby ? (sessionUp ? "" : (lastSessionProblem ?? "no session")) : "not nearby"
            setState(nearby: nearby, session: sessionUp, problem: problem)
        }
    }

    // "…[com.apple.universalcontrol:CONN] IDS 1A2B3C4D: Connected"
    // "…[com.apple.universalcontrol:CONN] IDS 1A2B3C4D: Disconnected (connectionControllerPeerCoordinatorDeactivated)"
    private func handleConnection(_ line: String) {
        guard let ids = line.range(of: "IDS ") else { return }
        let id = String(line[ids.upperBound...].prefix(8))
        guard id.count == 8, id.allSatisfy(\.isHexDigit) else { return }
        let rest = line[ids.upperBound...].dropFirst(8)

        if rest.hasPrefix(": Connected"), line.hasSuffix(": Connected") {
            if pinnedPeer == nil, id != peerID {
                peerID = id
                peerNearby = true
                defaults.set(id, forKey: "lastPeer")
                say("Other Mac detected: \(id)")
            }
            if id == peerID { setState(nearby: peerNearby, session: true, problem: "") }
        } else if rest.hasPrefix(": Disconnected"), id == peerID {
            let reason = rest.range(of: "(").map { String(rest[$0.upperBound...].prefix { $0 != ")" }) } ?? "unknown"
            // Cursor-at-the-edge handshakes that didn't complete ("agentExitedHotZone": the
            // cursor left the screen edge; "…RejectedMagicGlue": a crossing was turned down).
            // They aren't a lost session, so they neither start an outage nor replace the
            // reason for one already under way.
            if reason == "agentExitedHotZone" || reason.hasSuffix("RejectedMagicGlue") { return }
            let short = reason.replacingOccurrences(of: "connectionController", with: "")
            lastSessionProblem = "session ended (\(short))"
            setState(nearby: peerNearby, session: false, problem: lastSessionProblem!)
        }
    }

    // "…[com.apple.universalcontrol:PEER] P2P 1A2B3C4D/44D2: Response Failed: RPErrorDomain (-6722) …"
    // A connect request to the other Mac got no answer over peer-to-peer Wi-Fi. Only counts
    // during an outage and while the other Mac is still nearby: if it dropped off the Nearby
    // list (asleep, out of range), the proximity check is the problem, not the link.
    private func handleLinkFailure(_ line: String) {
        guard let peerID, line.contains("P2P \(peerID)/"), line.contains("Response Failed"),
              !healthy, peerNearby else { return }
        lastSessionProblem = linkFailedProblem
        setState(nearby: peerNearby, session: sessionUp, problem: linkFailedProblem)
        if !catchingUp { maybeRestartWiFi() }
    }

    private func setState(nearby: Bool, session: Bool, problem: String) {
        let wasHealthy = healthy
        peerNearby = nearby
        sessionUp = session
        if catchingUp { if !healthy, !problem.isEmpty { lastProblem = problem }; return }
        guard let peerID else { onChange(); return }

        if wasHealthy && !healthy {
            drops += 1
            outage += 1
            dropTime = Date()
            retryDelay = 30
            wifiRestartsThisOutage = 0
            lastProblem = problem
            say("⚠️  \(peerID) lost: \(problem) (drop #\(drops))")
            if autoRestart { scheduleRecovery(after: graceSeconds) }
        } else if !wasHealthy && healthy {
            let gap = dropTime.map { String(format: "%.1fs", Date().timeIntervalSince($0)) } ?? "?"
            say("✅ \(peerID) back after \(gap)  (drops: \(drops), restarts: \(restarts), Wi-Fi restarts: \(wifiRestarts))")
            dropTime = nil
            lastProblem = ""
        } else if !healthy, !problem.isEmpty, problem != lastProblem {
            lastProblem = problem
            say("   still lost: \(problem)")
        }
        onChange()
    }

    // Restart Universal Control while the outage lasts: after the grace period, then
    // backing off (30 s, 60 s, 120 s … up to 5 min) so an asleep or absent Mac isn't
    // hammered with restarts.
    private func scheduleRecovery(after delay: Double) {
        let thisOutage = outage
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard self.autoRestart, !self.healthy, self.outage == thisOutage else { return }
            self.restartUniversalControl(reason: self.lastProblem.isEmpty ? "auto" : self.lastProblem)
            let next = self.retryDelay
            self.retryDelay = min(self.retryDelay * 2, 300)
            self.scheduleRecovery(after: next)
        }
    }
}

// MARK: - Updates

// Checks the GitHub releases once a day. A newer release is downloaded, checked to be
// signed by the same developer as this copy (its designated requirement) and notarized,
// then swapped in place of this app, which relaunches. Copies built from source are
// ad-hoc signed, so a release never matches them and they're left alone.
final class Updater {
    static let repo = "FilipeCarvalhoWS/uc-keepalive"
    var onChange: () -> Void = {}
    private(set) var status = ""            // shown in the menu, e.g. "Update 1.3 available"
    private(set) var busy = false
    private var timer: Timer?
    let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    var autoInstall: Bool {
        get { defaults.object(forKey: "autoUpdate") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoUpdate"); say("Install updates automatically: \(newValue ? "on" : "off")") }
    }

    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { self.check(manual: false) }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { _ in self.check(manual: false) }
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let parts = { (s: String) in s.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            .split(separator: ".").map { Int($0) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    func check(manual: Bool) {
        guard !busy else { return }
        busy = true
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("UC-Keepalive/\(current)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, _, error in
            DispatchQueue.main.async { self.handleRelease(data: data, error: error, manual: manual) }
        }.resume()
    }

    private func handleRelease(data: Data?, error: Error?, manual: Bool) {
        guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else {
            finish(manual ? "Couldn't check for updates" : "", log: "Update check failed: \(error?.localizedDescription ?? "unexpected reply")")
            return
        }
        let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        guard Self.isNewer(version, than: current) else {
            finish(manual ? "Up to date (\(current))" : "", log: manual ? "Up to date (\(current))" : nil)
            return
        }
        let assets = json["assets"] as? [[String: Any]] ?? []
        guard let zip = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".zip") == true }),
              let urlString = zip["browser_download_url"] as? String, let url = URL(string: urlString) else {
            finish("Update \(version) available", log: "Update \(version) has no zip to download")
            return
        }
        guard autoInstall || manual else {
            finish("Update \(version) available", log: "Update \(version) available (automatic install off)")
            return
        }
        say("⬇️  Downloading update \(version)")
        status = "Downloading \(version)…"; onChange()
        URLSession.shared.downloadTask(with: url) { file, _, error in
            guard let file else {
                DispatchQueue.main.async { self.finish("Update \(version) available", log: "Download failed: \(error?.localizedDescription ?? "?")") }
                return
            }
            // The temporary file is deleted when this handler returns, so move it first.
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("uc-keepalive-update-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let zipURL = work.appendingPathComponent("update.zip")
            try? FileManager.default.moveItem(at: file, to: zipURL)
            DispatchQueue.global().async { self.install(zip: zipURL, in: work, version: version) }
        }.resume()
    }

    // Runs off the main thread.
    private func install(zip: URL, in work: URL, version: String) {
        func fail(_ why: String) {
            try? FileManager.default.removeItem(at: work)
            DispatchQueue.main.async { self.finish("Update \(version) available", log: "⚠️  Update \(version) not installed: \(why)") }
        }
        guard Watchdog.run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path]) == 0,
              let newApp = (try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil))?
                .first(where: { $0.pathExtension == "app" }) else { return fail("couldn't unzip it") }

        // Same developer as this copy, and notarized by Apple.
        guard Self.signedLikeMe(newApp) else { return fail("its signature doesn't match this app") }
        guard Watchdog.run("/usr/sbin/spctl", ["--assess", "--type", "execute", newApp.path]) == 0 else {
            return fail("it isn't notarized")
        }

        let target = URL(fileURLWithPath: Bundle.main.bundlePath)
        let old = work.appendingPathComponent("previous.app")
        do {
            try FileManager.default.moveItem(at: target, to: old)
            do { try FileManager.default.moveItem(at: newApp, to: target) }
            catch { try? FileManager.default.moveItem(at: old, to: target); throw error }
        } catch {
            return fail("couldn't replace \(target.path) (\(error.localizedDescription))")
        }
        say("✅ Installed update \(version), relaunching")
        // Relaunch once this process has quit.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "sleep 2; /usr/bin/open \"$0\"; rm -rf \"$1\"", target.path, work.path]
        try? relaunch.run()
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    static func signedLikeMe(_ app: URL) -> Bool {
        var me: SecCode?, requirement: SecRequirement?, other: SecStaticCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyDesignatedRequirement(me as! SecStaticCode, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &other) == errSecSuccess, let other else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidity(other, flags, requirement) == errSecSuccess
    }

    private func finish(_ newStatus: String, log: String?) {
        busy = false
        status = newStatus
        if let log { say(log) }
        onChange()
    }
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let scanner = Scanner()
    let watchdog = Watchdog()
    let updater = Updater()
    var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        say("UC Keepalive started")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.autoenablesItems = false   // items set their own isEnabled
        menu.delegate = self            // rebuilt each time it opens, so counts are current
        statusItem.menu = menu
        watchdog.onChange = { [weak self] in self?.refreshIcon() }
        scanner.start()
        watchdog.start()
        updater.onChange = { [weak self] in self?.refreshIcon() }
        updater.start()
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
        menu.addItem(label(watchdog.healthy ? "Other Mac connected" : "Other Mac lost: \(watchdog.lastProblem)"))
        menu.addItem(label("Drops: \(watchdog.drops)   Restarts: \(watchdog.restarts)   Wi-Fi restarts: \(watchdog.wifiRestarts)"))
        menu.addItem(.separator())
        menu.addItem(item("Open Log", #selector(openLog)))
        menu.addItem(item("Restart Universal Control Now", #selector(restartNow)))
        let auto = item("Auto-restart on Drop", #selector(toggleAutoRestart))
        auto.state = watchdog.autoRestart ? .on : .off
        menu.addItem(auto)
        menu.addItem(item("Restart Wi-Fi Now", #selector(restartWiFiNow)))
        let autoWiFi = item("Auto-restart Wi-Fi on Link Failure", #selector(toggleAutoRestartWiFi))
        autoWiFi.state = watchdog.autoRestartWiFi ? .on : .off
        menu.addItem(autoWiFi)
        let login = item("Open at Login", #selector(toggleOpenAtLogin))
        login.state = opensAtLogin ? .on : .off
        menu.addItem(login)
        menu.addItem(item("Reset Drop Count", #selector(resetCount)))
        menu.addItem(.separator())
        if !updater.status.isEmpty { menu.addItem(label(updater.status)) }
        let check = item(updater.busy ? "Checking for Updates…" : "Check for Updates", #selector(checkForUpdates))
        check.isEnabled = !updater.busy
        menu.addItem(check)
        let autoUpdate = item("Install Updates Automatically", #selector(toggleAutoUpdate))
        autoUpdate.state = updater.autoInstall ? .on : .off
        menu.addItem(autoUpdate)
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
    @objc func restartWiFiNow() { watchdog.restartWiFi(reason: "manual") }
    @objc func toggleAutoRestartWiFi() { watchdog.autoRestartWiFi.toggle() }
    @objc func resetCount() { watchdog.resetCount() }
    @objc func toggleOpenAtLogin() { setOpenAtLogin(!opensAtLogin) }
    @objc func checkForUpdates() { updater.check(manual: true) }
    @objc func toggleAutoUpdate() { updater.autoInstall.toggle() }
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

    // Antenna symbol: normal (follows the menu bar's colour) while the other Mac is
    // connected, orange while it's lost. The drop count sits next to it once there is one.
    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        let symbol = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right",
                             accessibilityDescription: "UC Keepalive")
        if watchdog.healthy {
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
        button.toolTip = watchdog.healthy ? "Other Mac connected" : "Other Mac lost: \(watchdog.lastProblem)"
    }
}

// --replay <file>: run the detection over a saved log and print what it would do.
if let i = CommandLine.arguments.firstIndex(of: "--replay"), i + 1 < CommandLine.arguments.count,
   let text = try? String(contentsOfFile: CommandLine.arguments[i + 1], encoding: .utf8) {
    replayMode = true
    let watchdog = Watchdog()
    for line in text.split(separator: "\n") {
        let stamp = line.split(separator: " ").dropFirst().first.map { String($0.prefix(8)) } ?? ""
        let before = (watchdog.healthy, watchdog.drops, watchdog.lastProblem)
        watchdog.handle(String(line))
        if before != (watchdog.healthy, watchdog.drops, watchdog.lastProblem) {
            print("\(stamp)  → \(watchdog.healthy ? "connected" : "LOST: \(watchdog.lastProblem)")")
        }
    }
    print("Drops detected: \(watchdog.drops)")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
