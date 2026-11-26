// Session Ping: a menu bar app that runs ping.sh at the TIMES in ping.conf,
// with a "Ping now" button. Pings only while the app is running; quit it to stop.
import Cocoa
import IOKit.pwr_mgt
import Network
import UserNotifications

let folder = Bundle.main.bundleURL.deletingLastPathComponent()

// Reads KEY="value" lines from ping.conf.
func loadConfig() -> [String: String] {
    let url = folder.appendingPathComponent("ping.conf")
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
    var config: [String: String] = [:]
    for line in text.split(separator: "\n") {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s.hasPrefix("#") { continue }
        let parts = s.split(separator: "=", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            config[parts[0]] = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        }
    }
    return config
}

class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let lastItem = NSMenuItem(title: "Last ping: none yet", action: nil, keyEquivalent: "")
    let replyItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let nextItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let settingsItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let windowItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let lateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    var times: [(hour: Int, minute: Int)] = []
    var fired = Set<String>()  // "yyyy-MM-dd HH:mm" slots already pinged
    var running = false
    var timer: Timer?
    var usageCheck = true            // USAGE_CHECK in ping.conf
    var margin: TimeInterval = 120   // MARGIN_MINUTES in ping.conf
    var deferredUntil: Date?         // a scheduled ping waiting for the current window to end
    var deferredReason = ""
    var failedReason: String?        // a scheduled ping that failed and is waiting to be retried
    var retryAt = Date.distantPast   // earliest time for the next retry
    var retryDelay: TimeInterval = 60
    var online = true                // updated by pathMonitor
    let pathMonitor = NWPathMonitor()
    var lastCheckError: String?      // last window check failure, so repeats aren't logged
    var screensAsleep = false
    var failStreak = 0               // scheduled pings failed in a row
    var lastTick = Date()
    var wokeAt: Date?                // end of the last sleep (or startup), for late-ping warnings
    var lateSlot: String?            // "HH:mm" of a slot that ran late because the Mac slept

    enum Window { case active(Date), idle, unknown(String) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setIcon("paperplane")
        let menu = NSMenu()
        for item in [lastItem, replyItem, nextItem, windowItem, settingsItem] {
            item.isEnabled = false
            menu.addItem(item)
        }
        replyItem.isHidden = true
        lateItem.action = #selector(showWakeFix)
        lateItem.target = self
        lateItem.isHidden = true
        menu.addItem(lateItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Ping now", action: #selector(pingNow), keyEquivalent: "p")
        menu.addItem(withTitle: "Check window", action: #selector(checkNow), keyEquivalent: "w")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open log", action: #selector(openLog), keyEquivalent: "l")
        menu.addItem(withTitle: "Edit settings…", action: #selector(editSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "Reload settings", action: #selector(reloadSettings), keyEquivalent: "r")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Session Ping", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu

        reloadSettings()
        // Slots that passed before the app started are not pinged on launch, so
        // rebuilding or reopening the app doesn't send an extra ping. Exception: when
        // the Mac itself just started up (login item), the latest missed slot is
        // pinged, the same as after waking from sleep.
        if ProcessInfo.processInfo.systemUptime > 600 {
            for p in passedSlots(Date()) { fired.insert(key(p.slot, on: p.day)) }
        } else {
            wokeAt = Date()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.tick() }

        // Online/offline changes. Coming back online retries a failed ping right away
        // (after a few seconds for DNS to settle).
        pathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let wasOnline = self.online
                self.online = path.status == .satisfied
                if self.online && !wasOnline {
                    if self.failedReason != nil { self.retryAt = Date().addingTimeInterval(5) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { self.tick() }
                }
                self.updateNext()
            }
        }
        pathMonitor.start(queue: .global(qos: .utility))

        registerForPowerEvents()

        // Keep the window line in the menu current: at launch, every 15 minutes, and
        // when the screen comes on. Skipped while the screen is off, so background
        // wakes at night stay short.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refreshWindow() }
        Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in self?.refreshWindow() }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = true
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self?.refreshWindow() }
        }

        // Asked once, at launch, while you're at the Mac.
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // Show notifications even though this is a menu bar app.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    // Posts a macOS notification. If notifications for Session Ping aren't allowed,
    // falls back to AppleScript's (shown as coming from Script Editor).
    func notify(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            } else {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", "on run argv", "-e",
                               "display notification (item 2 of argv) with title (item 1 of argv)",
                               "-e", "end run", title, body]
                try? p.run()
            }
        }
    }

    // MARK: Sleep and wake
    //
    // NSWorkspace only reports a full wake (lid open, screen on). Scheduled wakes and
    // macOS's own maintenance wakes are "dark wakes": the screen stays off and the Mac
    // sleeps again after a few seconds to ~45 s. IOKit reports every wake, so the app
    // acts right away instead of waiting for its 20-second timer. It also hears just
    // before the Mac sleeps, and holds off sleep (macOS allows up to 30 s) while a ping
    // or window check is still running.

    // iokit_common_msg() values; the C macros aren't visible to Swift.
    let msgCanSystemSleep: UInt32 = 0xe000_0270
    let msgSystemWillSleep: UInt32 = 0xe000_0280
    let msgSystemHasPoweredOn: UInt32 = 0xe000_0300
    var rootPort: io_connect_t = 0
    var powerNotifier: io_object_t = 0
    var pendingSleepAck: Int?   // a sleep we're holding off until work finishes
    var checks = 0              // window checks in progress
    var busy: Bool { running || checks > 0 }

    func registerForPowerEvents() {
        var port: IONotificationPortRef?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(refcon, &port, { refcon, _, type, arg in
            guard let refcon = refcon else { return }
            let me = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()
            me.powerEvent(type, Int(bitPattern: arg))
        }, &powerNotifier)
        if rootPort == 0 || port == nil {
            log("could not register for sleep/wake events; relying on the 20-second timer")
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(),
                           IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
    }

    // Runs on the main run loop.
    func powerEvent(_ type: UInt32, _ arg: Int) {
        switch type {
        case msgCanSystemSleep:
            // Idle sleep is only a request: refuse it while a ping is running.
            if busy { IOCancelPowerChange(rootPort, arg) } else { IOAllowPowerChange(rootPort, arg) }
        case msgSystemWillSleep:
            // This sleep will happen; it can only be delayed. Answer once work is done,
            // or after 25 s at most (macOS stops waiting at 30 s).
            if busy {
                pendingSleepAck = arg
                DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
                    self?.allowSleep(onlyIf: arg)
                }
            } else {
                IOAllowPowerChange(rootPort, arg)
            }
        case msgSystemHasPoweredOn:
            didWake()
        default:
            break
        }
    }

    func allowSleep(onlyIf arg: Int? = nil) {
        guard let pending = pendingSleepAck, arg == nil || arg == pending else { return }
        pendingSleepAck = nil
        IOAllowPowerChange(rootPort, pending)
    }

    // Called when a ping or check ends: let a held-off sleep go ahead.
    func workEnded() {
        if !busy { allowSleep() }
    }

    func didWake() {
        // Asks macOS to stay up 3 minutes. Honoured after a full wake; in a dark wake on
        // battery macOS may still sleep sooner, which is why we act immediately below.
        let id = stayAwake("Session Ping: checking for a due ping after wake")
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { IOPMAssertionRelease(id) }
        if failedReason != nil { retryAt = Date() }
        tick()
        // The network often needs a moment after waking; look again shortly.
        for delay in [3.0, 8.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.tick() }
        }
    }

    // Every slot time from yesterday and today that has already passed.
    func passedSlots(_ now: Date) -> [(slot: (hour: Int, minute: Int), day: Date, start: Date)] {
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        return times.flatMap { s in [yesterday, now].map { (slot: s, day: $0, start: slotDate(s, on: $0)) } }
            .filter { $0.start <= now }
    }

    // Blocks idle sleep until the returned assertion is released.
    func stayAwake(_ reason: String) -> IOPMAssertionID {
        var id = IOPMAssertionID(0)
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id)
        return id
    }

    func setIcon(_ symbol: String) {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Session Ping")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    func slotDate(_ slot: (hour: Int, minute: Int), on day: Date) -> Date {
        Calendar.current.date(bySettingHour: slot.hour, minute: slot.minute, second: 0, of: day)!
    }

    func key(_ slot: (hour: Int, minute: Int), on day: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: day) + String(format: " %02d:%02d", slot.hour, slot.minute)
    }

    // Every 20 s, and on wake / back online. Nothing is sent while offline: due pings
    // wait and go out as soon as the Mac is online again. If the Mac was asleep or off
    // at a slot time, the latest missed slot is pinged when it's back (older missed
    // ones are dropped, since one ping starts the window either way).
    func tick() {
        defer { updateNext() }
        let now = Date()
        // The timer runs every 20 s while awake, so a long gap means the Mac slept.
        if now.timeIntervalSince(lastTick) > 120 { wokeAt = now }
        lastTick = now
        guard online, !busy else { return }
        let passed = passedSlots(now)

        // A new slot is due (or was missed): it replaces any waiting retry or deferral.
        if let latest = passed.max(by: { $0.start < $1.start }),
           !fired.contains(key(latest.slot, on: latest.day)) {
            for p in passed { fired.insert(key(p.slot, on: p.day)) }
            failedReason = nil
            deferredUntil = nil
            let name = String(format: "%02d:%02d", latest.slot.hour, latest.slot.minute)
            noteLateness(slot: name, start: latest.start, now: now)
            slotDue(reason: "scheduled " + name)
            return
        }
        // A ping that was waiting for the window to end.
        if let due = deferredUntil, now >= due {
            deferredUntil = nil
            ping(reason: deferredReason)
            return
        }
        // A failed ping, retried with growing gaps (1, 2, 4, 8, then every 15 min)
        // until it works or the next slot replaces it.
        if let reason = failedReason, now >= retryAt {
            failedReason = nil
            slotDue(reason: reason)
        }
    }

    // Called when a ping finishes. A failed scheduled ping is queued for retry.
    func handleResult(ok: Bool, reason: String) {
        if ok {
            failedReason = nil
            retryDelay = 60
            failStreak = 0
            return
        }
        guard reason != "manual" else { return }
        failStreak += 1
        if failStreak == 3 {
            notify("Session Ping: pings keep failing",
                   "3 tries in a row failed (\(reason)). Still retrying. Open the log from the menu bar for the error.")
        }
        let base = reason.hasSuffix(", after failure") ? reason : reason + ", after failure"
        failedReason = base
        retryAt = Date().addingTimeInterval(retryDelay)
        log("\(reason): ping failed; retrying \(online ? "at \(hhmm(retryAt))" : "when back online")")
        retryDelay = min(retryDelay * 2, 900)
    }

    // A slot that runs more than 10 minutes late because the Mac was asleep gets a
    // menu warning with the pmset command that wakes the Mac at that time. An on-time
    // ping for the same slot clears it.
    func noteLateness(slot: String, start: Date, now: Date) {
        let late = now.timeIntervalSince(start)
        if late > 600, let woke = wokeAt, woke > start {
            lateSlot = slot
            lateItem.title = "⚠︎ \(slot) ping ran \(Int(late / 60)) min late: Mac was asleep…"
            lateItem.isHidden = false
            log("scheduled \(slot): \(Int(late / 60)) min late because the Mac was asleep")
        } else if late <= 600, lateSlot == slot {
            lateSlot = nil
            lateItem.isHidden = true
        }
    }

    @objc func showWakeFix() {
        guard let slot = lateSlot else { return }
        let command = "sudo pmset repeat wakeorpoweron MTWRFSU \(slot):00"
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Wake the Mac at \(slot)"
        alert.informativeText = """
            The \(slot) ping can only go out if the Mac is awake. Run this in Terminal to wake \
            it at \(slot) every day:

            \(command)

            Use the exact slot time: a wake even a minute early ends before the ping is due. \
            macOS keeps only one repeating wake, so this replaces any you already have.
            """
        alert.addButton(withTitle: "Copy command")
        alert.addButton(withTitle: "Close")
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
    }

    // A slot is due: ping now if no window is running, else wait until it ends
    // (plus the margin). When claude.ai can't be asked (sign-in expired, offline,
    // USAGE_CHECK off), the app's own record of windows decides instead.
    func slotDue(reason: String) {
        guard usageCheck else { pingOrWaitForEstimate(reason: reason); return }
        checkWindow { window in
            switch window {
            case .active(let reset):
                self.deferPing(until: reset, reason: reason)
            case .idle:
                self.ping(reason: reason)
            case .unknown:
                self.pingOrWaitForEstimate(reason: reason)
            }
        }
    }

    func pingOrWaitForEstimate(reason: String) {
        if let reset = estimatedReset() {
            log("\(reason): window check unavailable; by the app's record the window ends \(hhmm(reset))")
            deferPing(until: reset, reason: reason)
        } else {
            if usageCheck { log("\(reason): window check unavailable and no known window; pinging now") }
            ping(reason: reason)
        }
    }

    // MARK: The app's own record of the window
    //
    // Saved between launches. A successful check records its answer; a successful
    // ping (found in ping.log, so pings run by hand count too) starts a 5-hour window
    // unless a check showed it landed inside one that was already running.

    let defaults = UserDefaults.standard
    var checkedAt: Date? {
        get { defaults.object(forKey: "checkedAt") as? Date }
        set { defaults.set(newValue, forKey: "checkedAt") }
    }
    var checkedReset: Date? {   // nil: the check found no window running
        get { defaults.object(forKey: "checkedReset") as? Date }
        set { defaults.set(newValue, forKey: "checkedReset") }
    }

    func estimatedReset(now: Date = Date()) -> Date? {
        let lastPing = lastLoggedPing()
        func future(_ d: Date?) -> Date? { d.flatMap { $0 > now ? $0 : nil } }
        if let at = checkedAt, lastPing == nil || at > lastPing! {
            // Checked since the last ping. Right after a ping claude.ai can still
            // show no window for a little while, so a "none" then is ignored.
            if let reset = checkedReset { return future(reset) }
            if lastPing == nil || at.timeIntervalSince(lastPing!) > 600 { return nil }
        }
        guard let ping = lastPing else { return nil }
        if let reset = checkedReset, let at = checkedAt, at <= ping, reset > ping {
            return future(reset)   // the ping went into a window that was already running
        }
        return future(ping.addingTimeInterval(5 * 3600))
    }

    // Time of the last successful ping in ping.log (its header line is written
    // when the ping finishes). Reads only the end of the file.
    func lastLoggedPing() -> Date? {
        let url = folder.appendingPathComponent("ping.log")
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = handle.seekToEndOfFile()
        handle.seek(toFileOffset: size > 65536 ? size - 65536 : 0)
        guard let text = String(data: handle.readDataToEndOfFile(), encoding: .utf8) else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var header: Date?
        var last: Date?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("=== "), line.contains("  model=") {
                header = f.date(from: String(line.dropFirst(4).prefix(19)))
            } else if line == "exit=0", let h = header {
                last = h
            } else if line.hasPrefix("exit=") {
                header = nil
            }
        }
        return last
    }

    func deferPing(until reset: Date, reason: String) {
        let at = reset.addingTimeInterval(margin)
        deferredUntil = at
        deferredReason = reason + ", after reset"
        log("\(reason): current window runs until \(hhmm(reset)); pinging at \(hhmm(at))")
        updateNext()
    }

    // After a ping, check that it started a fresh window (resets about 5 h from now).
    // If the reset is still close, the ping landed in the old window: a scheduled
    // ping then tries once more after that window ends.
    func confirmWindow(reason: String) {
        guard usageCheck else { return }
        checkWindow { window in
            switch window {
            case .active(let reset):
                if reset.timeIntervalSinceNow < 4 * 3600 {
                    if reason.hasPrefix("scheduled") && !reason.hasSuffix("retry") {
                        self.log("\(reason): ping landed in the old window (resets \(self.hhmm(reset))); retrying after it")
                        self.deferPing(until: reset, reason: reason + ", retry")
                    } else {
                        self.log("\(reason): ping landed in the window that resets at \(self.hhmm(reset))")
                    }
                } else {
                    self.log("\(reason): new window confirmed, resets at \(self.hhmm(reset))")
                }
            case .idle:
                self.log("\(reason): claude.ai shows no window yet; checking again in 2 minutes")
                DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
                    self?.checkWindow { window in
                        if case .active(let reset) = window {
                            self?.log("\(reason): new window confirmed, resets at \(self?.hhmm(reset) ?? "?")")
                        }
                    }
                }
            case .unknown:
                break  // logged by showWindow
            }
        }
    }

    @objc func checkNow() {
        windowItem.title = "Checking window…"
        checkWindow { _ in }
    }

    // Background refresh for the menu only; ping timing never depends on it.
    func refreshWindow() {
        guard usageCheck, online, !busy, !screensAsleep else { return }
        checkWindow { _ in }
    }

    // Updates the menu line, and logs a failed check once (not every 15 minutes).
    func showWindow(_ window: Window, usedPercent: Double?) {
        let used = usedPercent.map { String(format: "%.0f%% used · ", $0) } ?? ""
        switch window {
        case .active(let reset):
            windowItem.title = "Session: \(used)resets \(hhmm(reset))"
            checkedAt = Date()
            checkedReset = reset
        case .idle:
            windowItem.title = "Session: none running"
            checkedAt = Date()
            checkedReset = nil
        case .unknown(let why):
            windowItem.title = estimatedReset().map { "Session: resets ~\(hhmm($0)) (app's record)" }
                ?? "Session: unknown (see log)"
            if why != lastCheckError { log("window check failed: \(why)") }
            lastCheckError = why
            return
        }
        if lastCheckError != nil { log("window check working again") }
        lastCheckError = nil
    }

    // Runs usage.sh (sends no message) and reads five_hour.resets_at.
    // Calls back on the main thread.
    func checkWindow(_ done: @escaping (Window) -> Void) {
        let awake = stayAwake("Session Ping: checking the usage window")
        checks += 1
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [folder.appendingPathComponent("usage.sh").path]
        let pipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errPipe
        process.terminationHandler = { p in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let ok = p.terminationStatus == 0
            let result = AppDelegate.parseWindow(ok ? data : errData + data, ok: ok)
            let used = AppDelegate.parseUsedPercent(data)
            let note = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            DispatchQueue.main.async {
                IOPMAssertionRelease(awake)
                self.checks -= 1
                if ok && !note.isEmpty { self.log("window check: \(note)") }
                self.showWindow(result, usedPercent: used)
                done(result)
                self.workEnded()
            }
        }
        do {
            try process.run()
        } catch {
            IOPMAssertionRelease(awake)
            checks -= 1
            showWindow(.unknown(error.localizedDescription), usedPercent: nil)
            done(.unknown(error.localizedDescription))
            workEnded()
        }
    }

    static func parseWindow(_ data: Data, ok: Bool, now: Date = Date()) -> Window {
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard ok, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .unknown(text.isEmpty ? "no reply" : String(text.prefix(120)))
        }
        // five_hour is null, or has no resets_at, when no window is running.
        guard let five = json["five_hour"] as? [String: Any],
              let s = five["resets_at"] as? String else { return .idle }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let reset = withFraction.date(from: s) ?? ISO8601DateFormatter().date(from: s) else {
            return .unknown("can't read resets_at \(s)")
        }
        return reset > now ? .active(reset) : .idle
    }

    // five_hour.utilization: percent of the 5-hour limit used so far.
    static func parseUsedPercent(_ data: Data) -> Double? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let five = json["five_hour"] as? [String: Any] else { return nil }
        return (five["utilization"] as? NSNumber)?.doubleValue
    }

    func hhmm(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    // Adds a line to ping.log for decisions made without pinging.
    func log(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "=== \(f.string(from: Date()))  \(text)\n"
        let url = folder.appendingPathComponent("ping.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
            try? handle.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    func updateNext() {
        let now = Date()
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now)!
        let upcoming = times.flatMap { [slotDate($0, on: now), slotDate($0, on: tomorrow)] }
            .filter { $0 > now }.min()
        if failedReason != nil {
            nextItem.title = online ? "Next ping: retry at \(hhmm(max(retryAt, now)))"
                                    : "Next ping: retry when back online"
            return
        }
        if !online {
            nextItem.title = "Offline: due pings wait until back online"
            return
        }
        if let due = deferredUntil, upcoming == nil || due <= upcoming! {
            nextItem.title = "Next ping: \(hhmm(due)) (after window reset)"
            return
        }
        guard let next = upcoming else { nextItem.title = "Next ping: no times set"; return }
        // If the window will still be running at the next slot, that ping waits for it.
        if let reset = estimatedReset(), reset > next {
            nextItem.title = "Next ping: ~\(hhmm(reset.addingTimeInterval(margin))) (\(hhmm(next)) slot, after reset)"
            return
        }
        nextItem.title = "Next ping: " + hhmm(next)
    }

    @objc func reloadSettings() {
        let config = loadConfig()
        times = (config["TIMES"] ?? "").split(separator: " ").compactMap { t in
            let hm = t.split(separator: ":").compactMap { Int($0) }
            return hm.count == 2 ? (hm[0], hm[1]) : nil
        }
        usageCheck = (config["USAGE_CHECK"] ?? "on").lowercased() != "off"
        margin = (Double(config["MARGIN_MINUTES"] ?? "") ?? 2) * 60
        windowItem.isHidden = !usageCheck
        if !usageCheck { windowItem.title = "" }
        settingsItem.title = "\(config["MODEL"] ?? "?"), effort \(config["EFFORT"] ?? "?") at \(config["TIMES"] ?? "-")"
        updateNext()
    }

    @objc func pingNow() { ping(reason: "manual") }

    func ping(reason: String) {
        if running { return }
        running = true
        setIcon("hourglass")
        lastItem.title = "Pinging…"
        let awake = stayAwake("Session Ping: sending a ping")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [folder.appendingPathComponent("ping.sh").path]
        process.environment = ProcessInfo.processInfo.environment.merging(["PING_REASON": reason]) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.terminationHandler = { p in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let reply = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            DispatchQueue.main.async {
                IOPMAssertionRelease(awake)
                self.finished(ok: p.terminationStatus == 0, reply: reply, reason: reason)
            }
        }
        do {
            try process.run()
        } catch {
            IOPMAssertionRelease(awake)
            finished(ok: false, reply: error.localizedDescription, reason: reason)
        }
    }

    func finished(ok: Bool, reply: String, reason: String) {
        running = false
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        lastItem.title = "Last ping: \(f.string(from: Date())) \(ok ? "✓" : "✗ failed") (\(reason))"
        let oneLine = reply.replacingOccurrences(of: "\n", with: " ")
        replyItem.title = "  " + (oneLine.count > 60 ? String(oneLine.prefix(60)) + "…" : oneLine)
        replyItem.isHidden = oneLine.isEmpty
        setIcon(ok ? "paperplane" :"exclamationmark.triangle")
        handleResult(ok: ok, reason: reason)
        if ok { confirmWindow(reason: reason) }
        updateNext()
        workEnded()
    }

    @objc func openLog() {
        let log = folder.appendingPathComponent("ping.log")
        if !FileManager.default.fileExists(atPath: log.path) {
            FileManager.default.createFile(atPath: log.path, contents: nil)
        }
        NSWorkspace.shared.open(log)
    }

    // Always TextEdit: ".conf" files are often claimed by other apps (e.g. VPN clients).
    @objc func editSettings() {
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([folder.appendingPathComponent("ping.conf")],
                                withApplicationAt: textEdit,
                                configuration: NSWorkspace.OpenConfiguration())
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // menu bar only, no Dock icon
app.run()
