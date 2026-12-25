import AppKit
import CoreGraphics
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import SQLite3

// MARK: - Private Apple APIs (DisplayServices + login.framework)

private final class SystemBridge {
    typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    typealias LockScreenFn = @convention(c) () -> Void

    private let getBrightnessFn: GetBrightnessFn?
    private let setBrightnessFn: SetBrightnessFn?
    private let lockScreenFn: LockScreenFn?

    init() {
        if let ds = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) {
            getBrightnessFn = dlsym(ds, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetBrightnessFn.self) }
            setBrightnessFn = dlsym(ds, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetBrightnessFn.self) }
        } else {
            getBrightnessFn = nil
            setBrightnessFn = nil
        }
        if let login = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY) {
            lockScreenFn = dlsym(login, "SACLockScreenImmediate").map { unsafeBitCast($0, to: LockScreenFn.self) }
        } else {
            lockScreenFn = nil
        }
    }

    func builtinDisplayID() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// True if a physical external monitor is attached (ignores headless virtual test displays).
    func hasRealExternalDisplay() -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return false }
        for id in ids.prefix(Int(count)) {
            if CGDisplayIsBuiltin(id) != 0 { continue }
            // Ignore known virtual display (vdisplay / Claude Test Display)
            if CGDisplayVendorNumber(id) == 0xC1A0 && CGDisplayModelNumber(id) == 0x7E57 { continue }
            return true
        }
        return false
    }

    func getBuiltinBrightness() -> Float? {
        guard let id = builtinDisplayID(), let fn = getBrightnessFn else { return nil }
        var value: Float = 0
        return fn(id, &value) == 0 ? value : nil
    }

    func setBuiltinBrightness(_ value: Float) {
        guard let id = builtinDisplayID(), let fn = setBrightnessFn else { return }
        _ = fn(id, max(0, min(1, value)))
    }

    func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    func lockScreenNow() {
        guard !isScreenLocked() else { return }
        lockScreenFn?()
    }

    func readIOPMRootBool(_ key: String) -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        if let n = IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber {
            return n.boolValue
        }
        return false
    }

    func readPowerState() -> (onAC: Bool, batteryPct: Int) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return (true, 100)
        }
        let srcType = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as String?
        let onAC = (srcType == kIOPSACPowerValue)
        var pct = 100
        if let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                if let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                   let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                   let maxCap = desc[kIOPSMaxCapacityKey] as? Int, maxCap > 0 {
                    pct = (cur * 100) / maxCap
                    break
                }
            }
        }
        return (onAC, pct)
    }
}

// MARK: - Persistent Unix Socket Client to methamphetamined

private final class DaemonClient {
    private let sockPath = "/var/run/methamphetamine.sock"
    private var fd: Int32 = -1
    private(set) var connected = false
    private(set) var lastReportedSleepDisabled: Bool?

    private func disconnect() {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        connected = false
    }

    @discardableResult
    func ensureConnected() -> Bool {
        if fd >= 0 { return true }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<min(bytes.count, raw.count - 1) {
                raw[i] = bytes[i]
            }
        }

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            close(s)
            connected = false
            return false
        }
        fd = s
        connected = true
        return true
    }

    /// Sends a single command ("0", "1", "sleepnow", "status") and returns resulting SleepDisabled state.
    @discardableResult
    func send(_ cmd: String) -> Bool? {
        for attempt in 0..<2 {
            if !ensureConnected() { return nil }
            let payload = Array((cmd + "\n").utf8)
            let sent = payload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if sent != payload.count {
                disconnect()
                if attempt == 0 { continue }
                return nil
            }
            var buf = [UInt8](repeating: 0, count: 64)
            let n = read(fd, &buf, buf.count)
            if n <= 0 {
                disconnect()
                if attempt == 0 { continue }
                return nil
            }
            if let resp = String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               resp.hasPrefix("ok ") {
                let state = resp.hasSuffix("1")
                lastReportedSleepDisabled = state
                return state
            }
            return nil
        }
        return nil
    }

    func shutdown() {
        _ = send("0")
        disconnect()
    }
}

// MARK: - Lightweight T3 Code Running-Turn Detector (in-process libsqlite3)

private final class T3Detector {
    private let dbPath = (NSHomeDirectory() as NSString).appendingPathComponent(".t3/userdata/statev2.sqlite")
    private let sql = """
        SELECT COUNT(*)
        FROM orchestration_v2_projection_provider_turns pt
        JOIN orchestration_v2_projection_threads t ON t.thread_id = pt.thread_id
        WHERE pt.status = 'running'
          AND pt.completed_at IS NULL
          AND t.deleted_at IS NULL
          AND t.archived_at IS NULL
        """

    var isAvailable: Bool {
        FileManager.default.fileExists(atPath: dbPath)
    }

    func runningTurnCount() -> Int {
        let t3Running = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.t3tools.t3code" }
        guard t3Running, isAvailable else { return 0 }

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return 0
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }

        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }
}

// MARK: - Lid Behavior Mode

private enum LidMode: String, CaseIterable {
    case awake      // Stay awake, built-in brightness = 0, unlocked (CUA-safe)
    case lockClose  // Stay awake, built-in brightness = 0, lock immediately on lid close
    case lockOpen   // Stay awake, built-in brightness = 0, unlocked while closed (CUA-safe), lock immediately on lid open
    case sleep      // Normal macOS sleep on lid close

    var title: String {
        switch self {
        case .awake:     return "Stay Awake (Screen Off)"
        case .lockClose: return "Lock on Close"
        case .lockOpen:  return "Lock on Open (CUA)"
        case .sleep:     return "Sleep"
        }
    }

    var shortLabel: String {
        switch self {
        case .awake:     return "Stay Awake"
        case .lockClose: return "Lock on Close"
        case .lockOpen:  return "Lock on Open"
        case .sleep:     return "Sleep"
        }
    }

    var wantsLock: Bool {
        self == .lockClose || self == .lockOpen
    }
}

// MARK: - Menu Bar Icon

private enum MenuBarIcon: String, CaseIterable {
    case hexagon
    case pulse
    case molecule
    case diamond
    case dot
    case power
    case flask
    case pills
    case capsule
    case lightbulb
    case macbook
    case eye
    case clamshell

    var title: String {
        switch self {
        case .hexagon:   return "Hexagon"
        case .pulse:     return "Pulse"
        case .molecule:  return "Molecule"
        case .diamond:   return "Diamond"
        case .dot:       return "Dot"
        case .power:     return "Power"
        case .flask:     return "Flask"
        case .pills:     return "Pills"
        case .capsule:   return "Capsule"
        case .lightbulb: return "Lightbulb"
        case .macbook:   return "MacBook"
        case .eye:       return "Eye"
        case .clamshell: return "Clamshell"
        }
    }

    func image(awake: Bool, forMenu: Bool = false) -> NSImage? {
        let img: NSImage?
        switch self {
        case .hexagon:
            img = sfSymbol(awake ? "hexagon.fill" : "hexagon", forMenu: forMenu)
        case .pulse:
            img = awake ? sfSymbol("waveform.path.ecg", forMenu: forMenu) : makeFlatlineImage(forMenu: forMenu)
        case .molecule:
            img = makeMoleculeImage(awake: awake, forMenu: forMenu)
        case .diamond:
            img = sfSymbol(awake ? "diamond.fill" : "diamond", forMenu: forMenu)
        case .dot:
            img = sfSymbol(awake ? "circle.inset.filled" : "circle.dotted", forMenu: forMenu)
        case .power:
            img = sfSymbol(awake ? "power" : "power.dotted", forMenu: forMenu)
        case .flask:
            img = sfSymbol(awake ? "flask.fill" : "flask", forMenu: forMenu)
        case .pills:
            img = sfSymbol(awake ? "pills.fill" : "pills", forMenu: forMenu)
        case .capsule:
            img = sfSymbol(awake ? "capsule.fill" : "capsule", forMenu: forMenu)
        case .lightbulb:
            img = sfSymbol(awake ? "lightbulb.max.fill" : "lightbulb", forMenu: forMenu)
        case .macbook:
            img = sfSymbol(awake ? "macbook" : "zzz", forMenu: forMenu)
        case .eye:
            img = makeEyeImage(awake: awake, forMenu: forMenu)
        case .clamshell:
            img = makeClamshellImage(awake: awake, forMenu: forMenu)
        }
        img?.isTemplate = true
        return img
    }

    private func sfSymbol(_ name: String, forMenu: Bool) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: "Methamphetamine") else { return nil }
        if forMenu {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            return base.withSymbolConfiguration(cfg) ?? base
        }
        return base
    }

    private func makeFlatlineImage(forMenu: Bool) -> NSImage {
        let scale: CGFloat = forMenu ? 0.85 : 1.0
        let size = NSSize(width: 18 * scale, height: 16 * scale)
        return NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: scale, y: scale)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: 2.0, y: 8.0))
            ctx.addLine(to: CGPoint(x: 16.0, y: 8.0))
            ctx.strokePath()
            return true
        }
    }

    private func makeMoleculeImage(awake: Bool, forMenu: Bool) -> NSImage {
        let scale: CGFloat = forMenu ? 0.85 : 1.0
        let size = NSSize(width: 21 * scale, height: 16 * scale)
        return NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: scale, y: scale)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            let cx: CGFloat = 6.2, cy: CGFloat = 8.0, r: CGFloat = 4.6
            var pts: [CGPoint] = []
            for i in 0..<6 {
                let angle = CGFloat(i) * (.pi / 3.0)
                pts.append(CGPoint(x: cx + r * cos(angle), y: cy + r * sin(angle)))
            }
            let hex = CGMutablePath()
            hex.move(to: pts[0])
            for i in 1..<6 { hex.addLine(to: pts[i]) }
            hex.closeSubpath()

            if awake {
                ctx.addPath(hex)
                ctx.fillPath()
                ctx.setLineWidth(1.65)
            } else {
                ctx.setLineWidth(1.3)
                ctx.addPath(hex)
                ctx.strokePath()
                ctx.setLineWidth(1.0)
                ctx.addEllipse(in: CGRect(x: cx - 2.0, y: cy - 2.0, width: 4.0, height: 4.0))
                ctx.strokePath()
                ctx.setLineWidth(1.25)
            }

            // CH2-CH(CH3)-NH-CH3 zigzag chain attached at pts[0]
            let chain = CGMutablePath()
            chain.move(to: pts[0])
            chain.addLine(to: CGPoint(x: 13.6, y: 10.6))
            chain.addLine(to: CGPoint(x: 16.4, y: 8.0))
            chain.addLine(to: CGPoint(x: 19.6, y: 10.6))
            chain.move(to: CGPoint(x: 16.4, y: 8.0))
            chain.addLine(to: CGPoint(x: 16.4, y: 4.2))
            ctx.addPath(chain)
            ctx.strokePath()
            return true
        }
    }

    private func makeEyeImage(awake: Bool, forMenu: Bool) -> NSImage {
        let scale: CGFloat = forMenu ? 0.85 : 1.0
        let size = NSSize(width: 19 * scale, height: 16 * scale)
        return NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: scale, y: scale)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            if awake {
                ctx.setLineWidth(1.5)
                let p = CGMutablePath()
                p.move(to: CGPoint(x: 1.8, y: 8.0))
                p.addQuadCurve(to: CGPoint(x: 17.2, y: 8.0), control: CGPoint(x: 9.5, y: 14.8))
                p.addQuadCurve(to: CGPoint(x: 1.8, y: 8.0), control: CGPoint(x: 9.5, y: 1.2))
                p.closeSubpath()
                ctx.addPath(p)
                ctx.strokePath()
                ctx.fillEllipse(in: CGRect(x: 6.9, y: 5.4, width: 5.2, height: 5.2))
            } else {
                ctx.setLineWidth(1.5)
                let p = CGMutablePath()
                p.move(to: CGPoint(x: 2.2, y: 9.5))
                p.addQuadCurve(to: CGPoint(x: 16.8, y: 9.5), control: CGPoint(x: 9.5, y: 3.8))
                ctx.addPath(p)
                ctx.strokePath()
                ctx.setLineWidth(1.2)
                let lashes = CGMutablePath()
                lashes.move(to: CGPoint(x: 5.4, y: 6.9)); lashes.addLine(to: CGPoint(x: 4.2, y: 4.9))
                lashes.move(to: CGPoint(x: 9.5, y: 6.5)); lashes.addLine(to: CGPoint(x: 9.5, y: 4.3))
                lashes.move(to: CGPoint(x: 13.6, y: 6.9)); lashes.addLine(to: CGPoint(x: 14.8, y: 4.9))
                ctx.addPath(lashes)
                ctx.strokePath()
            }
            return true
        }
    }

    private func makeClamshellImage(awake: Bool, forMenu: Bool) -> NSImage {
        let scale: CGFloat = forMenu ? 0.85 : 1.0
        let size = NSSize(width: 20 * scale, height: 16 * scale)
        return NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: scale, y: scale)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            let lidRect = CGRect(x: 1.5, y: 4.8, width: 17.0, height: 4.0)
            let path = CGPath(roundedRect: lidRect, cornerWidth: 1.8, cornerHeight: 1.8, transform: nil)
            if awake {
                ctx.setLineWidth(1.5)
                ctx.addPath(path)
                ctx.strokePath()
                ctx.setLineWidth(0.85)
                ctx.move(to: CGPoint(x: 2.8, y: 6.8))
                ctx.addLine(to: CGPoint(x: 17.2, y: 6.8))
                ctx.strokePath()
                ctx.fillEllipse(in: CGRect(x: 8.3, y: 10.6, width: 3.4, height: 3.4))
            } else {
                ctx.setLineWidth(1.35)
                ctx.addPath(path)
                ctx.strokePath()
                ctx.setLineWidth(1.1)
                ctx.strokeEllipse(in: CGRect(x: 8.5, y: 10.8, width: 3.0, height: 3.0))
            }
            return true
        }
    }
}

// MARK: - Main Application Controller

@MainActor
private final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let sys = SystemBridge()
    private let daemon = DaemonClient()
    private let t3 = T3Detector()
    private let defaults = UserDefaults.standard

    // Persisted settings
    private var lidMode: LidMode {
        get { LidMode(rawValue: defaults.string(forKey: "lidMode") ?? "") ?? .awake }
        set { defaults.set(newValue.rawValue, forKey: "lidMode") }
    }
    private var menuBarIcon: MenuBarIcon {
        get { MenuBarIcon(rawValue: defaults.string(forKey: "menuBarIcon") ?? "") ?? .hexagon }
        set { defaults.set(newValue.rawValue, forKey: "menuBarIcon") }
    }
    private var onlyWhenPluggedIn: Bool {
        get { defaults.object(forKey: "onlyWhenPluggedIn") == nil ? true : defaults.bool(forKey: "onlyWhenPluggedIn") }
        set { defaults.set(newValue, forKey: "onlyWhenPluggedIn") }
    }
    private var waitForT3: Bool {
        get { defaults.object(forKey: "waitForT3") == nil ? true : defaults.bool(forKey: "waitForT3") }
        set { defaults.set(newValue, forKey: "waitForT3") }
    }
    private var savedBrightness: Float {
        get {
            let v = defaults.float(forKey: "savedBrightness")
            return v > 0.02 ? v : 0.65
        }
        set {
            if newValue > 0.02 { defaults.set(newValue, forKey: "savedBrightness") }
        }
    }

    // Transient runtime state
    private var overrideUntil: TimeInterval? // nil = none, 0 = indefinite, >0 = epoch
    private var overrideMinutesTag: Int?     // tracks which submenu item is active
    private var onAC: Bool = true
    private var batteryPct: Int = 100
    private var lidClosed: Bool = false
    private var sleepDisabled: Bool = false
    private var activeT3Runs: Int = 0
    private var didDimForLid: Bool = false
    private var awakeWhileClosed: Bool = false
    private var deferredLockForT3: Bool = false
    private var displayAssertionID: IOPMAssertionID = 0

    // Event sources & selective timers (zero polling when idle)
    private var powerRunLoopSource: CFRunLoopSource?
    private var ioNotifyPort: IONotificationPortRef?
    private var ioInterestObj: io_object_t = 0
    private var t3Timer: Timer?
    private var overrideTimer: Timer?
    private var reconnectTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard so two menu bar apps never compete for the daemon socket
        if let bid = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        signal(SIGPIPE, SIG_IGN)
        menu.delegate = self
        statusItem.menu = menu

        // Initial state snapshot
        let p = sys.readPowerState()
        onAC = p.onAC
        batteryPct = p.batteryPct
        lidClosed = sys.readIOPMRootBool("AppleClamshellState")
        if waitForT3 { activeT3Runs = t3.runningTurnCount() }

        setupPowerNotifications()
        setupClamshellNotifications()
        setupWakeNotifications()
        updateT3Timer()

        reconcile(reason: "launch")
    }

    func applicationWillTerminate(_ notification: Notification) {
        releaseDisplayAssertion()
        if didDimForLid {
            sys.setBuiltinBrightness(savedBrightness)
            didDimForLid = false
        }
        daemon.shutdown()
    }

    // MARK: - Event-driven macOS observers (0% idle CPU)

    private func setupPowerNotifications() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ rawCtx in
            guard let rawCtx else { return }
            MainActor.assumeIsolated {
                let me = Unmanaged<AppController>.fromOpaque(rawCtx).takeUnretainedValue()
                me.handlePowerChange()
            }
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            powerRunLoopSource = src
        }
    }

    private func setupClamshellNotifications() {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return }
        defer { IOObjectRelease(root) }

        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        ioNotifyPort = port
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let kr = IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { rawCtx, _, _, _ in
            guard let rawCtx else { return }
            MainActor.assumeIsolated {
                let me = Unmanaged<AppController>.fromOpaque(rawCtx).takeUnretainedValue()
                me.handleClamshellNotification()
            }
        }, ctx, &ioInterestObj)
        if kr != KERN_SUCCESS {
            IONotificationPortDestroy(port)
            ioNotifyPort = nil
        }
    }

    private func setupWakeNotifications() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handlePowerChange()
                self.handleClamshellNotification()
                if !self.lidClosed && self.didDimForLid {
                    self.sys.setBuiltinBrightness(self.savedBrightness)
                    self.didDimForLid = false
                }
            }
        }
    }

    private func updateT3Timer() {
        t3Timer?.invalidate()
        t3Timer = nil
        guard t3.isAvailable && waitForT3 else {
            activeT3Runs = 0
            return
        }
        activeT3Runs = t3.runningTurnCount()
        // Lightweight in-process SQLite check every 3s only while Wait-for-T3 is enabled
        t3Timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollT3()
            }
        }
        t3Timer?.tolerance = 0.8
    }

    private func scheduleOverrideExpiry() {
        overrideTimer?.invalidate()
        overrideTimer = nil
        guard let until = overrideUntil, until > 0 else { return }
        let remaining = until - Date().timeIntervalSince1970
        if remaining <= 0 {
            overrideUntil = nil
            overrideMinutesTag = nil
            reconcile(reason: "timer-expired")
            return
        }
        overrideTimer = Timer.scheduledTimer(withTimeInterval: remaining + 0.2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.overrideUntil = nil
                self.overrideMinutesTag = nil
                self.reconcile(reason: "timer-expired")
            }
        }
    }

    private func scheduleReconnectIfNeeded() {
        if daemon.connected {
            reconnectTimer?.invalidate()
            reconnectTimer = nil
            return
        }
        guard reconnectTimer == nil else { return }
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.daemon.ensureConnected() {
                    self.reconnectTimer?.invalidate()
                    self.reconnectTimer = nil
                    self.reconcile(reason: "reconnected")
                }
            }
        }
    }

    // MARK: - Core Event Handlers

    private func handlePowerChange() {
        let p = sys.readPowerState()
        let changed = (p.onAC != onAC) || (p.batteryPct != batteryPct)
        onAC = p.onAC
        batteryPct = p.batteryPct
        if changed {
            reconcile(reason: "power")
        }
    }

    private func pollT3() {
        let prev = activeT3Runs
        let cur = t3.runningTurnCount()
        guard cur != prev else { return }
        activeT3Runs = cur

        // Key transition: all T3 threads just finished while lid is closed!
        if prev > 0 && cur == 0 && lidClosed {
            reconcile(reason: "t3-finished-closed")
            // If we stay awake (e.g. on AC) and mode wants lock, lock right now since T3 is done!
            if wantAwakeNow() && (lidMode.wantsLock || deferredLockForT3) {
                deferredLockForT3 = false
                releaseDisplayAssertion()
                sys.lockScreenNow()
            }
            return
        }

        reconcile(reason: "t3-changed")
    }

    private func handleClamshellNotification() {
        let nowClosed = sys.readIOPMRootBool("AppleClamshellState")
        guard nowClosed != lidClosed else { return }
        lidClosed = nowClosed

        if nowClosed {
            onLidClosed()
        } else {
            onLidOpened()
        }
    }

    private func onLidClosed() {
        // Refresh T3 count synchronously at the moment of lid close
        if waitForT3 { activeT3Runs = t3.runningTurnCount() }
        reconcile(reason: "lid-close")

        guard wantAwakeNow() else {
            awakeWhileClosed = false
            deferredLockForT3 = false
            return
        }

        awakeWhileClosed = true
        dimBuiltinDisplay()

        let t3Busy = waitForT3 && activeT3Runs > 0
        if t3Busy {
            // Keep display pipeline alive & unlocked so CUA / vdisplay inside T3 can finish!
            acquireDisplayAssertion()
            deferredLockForT3 = lidMode.wantsLock
        } else {
            deferredLockForT3 = false
            switch lidMode {
            case .awake:
                acquireDisplayAssertion()
            case .lockOpen:
                acquireDisplayAssertion()
            case .lockClose:
                releaseDisplayAssertion()
                sys.lockScreenNow()
            case .sleep:
                // Only reached when a timed Keep Awake override is active while mode == .sleep
                acquireDisplayAssertion()
            }
        }
    }

    private func onLidOpened() {
        releaseDisplayAssertion()
        let shouldLockOnOpen = awakeWhileClosed && (lidMode == .lockOpen || deferredLockForT3)
        awakeWhileClosed = false
        deferredLockForT3 = false

        if shouldLockOnOpen {
            // Lock FIRST while backlight is still 0 so desktop never flashes, then restore brightness
            sys.lockScreenNow()
            if didDimForLid {
                didDimForLid = false
                let target = savedBrightness
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.sys.setBuiltinBrightness(target)
                }
            }
        } else if didDimForLid {
            didDimForLid = false
            sys.setBuiltinBrightness(savedBrightness)
        }

        refreshIcon()
    }

    // MARK: - Policy Evaluation & Daemon Sync

    private func hasActiveTimerOverride() -> Bool {
        guard let until = overrideUntil else { return false }
        if until == 0 { return true }
        if Date().timeIntervalSince1970 < until { return true }
        overrideUntil = nil
        overrideMinutesTag = nil
        return false
    }

    private func wantAwakeNow() -> Bool {
        // Safety guard: never drain battery below 10% while unplugged
        if !onAC && batteryPct < 10 {
            if overrideUntil != nil {
                overrideUntil = nil
                overrideMinutesTag = nil
            }
            return false
        }
        if hasActiveTimerOverride() { return true }
        if waitForT3 && activeT3Runs > 0 { return true }
        if lidMode == .sleep { return false }
        if onlyWhenPluggedIn && !onAC { return false }
        return true
    }

    private func reconcile(reason: String) {
        let want = wantAwakeNow()
        let wasAwake = sleepDisabled

        if !want && wasAwake && lidClosed && !sys.hasRealExternalDisplay() {
            // Transitioning from awake -> sleep while lid is closed (no real external monitor)
            releaseDisplayAssertion()
            awakeWhileClosed = false
            if lidMode.wantsLock || deferredLockForT3 {
                deferredLockForT3 = false
                sys.lockScreenNow()
            }
            if let res = daemon.send("sleepnow") {
                sleepDisabled = res
            } else {
                sleepDisabled = sys.readIOPMRootBool("SleepDisabled")
            }
        } else {
            if let res = daemon.send(want ? "1" : "0") {
                sleepDisabled = res
            } else {
                sleepDisabled = sys.readIOPMRootBool("SleepDisabled")
            }
        }

        scheduleReconnectIfNeeded()
        refreshIcon()
    }

    // MARK: - Built-in Display Brightness & Assertion Helpers

    private func dimBuiltinDisplay() {
        // Don't dim if a physical external monitor is driving clamshell (macOS already powers off panel)
        guard !sys.hasRealExternalDisplay() else { return }
        if !didDimForLid, let current = sys.getBuiltinBrightness(), current > 0.02 {
            savedBrightness = current
        }
        sys.setBuiltinBrightness(0.0)
        didDimForLid = true

        // Re-assert 0.0 shortly after lid close in case macOS nudges backlight on clamshell transition
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.lidClosed, self.didDimForLid else { return }
            self.sys.setBuiltinBrightness(0.0)
        }
    }

    private func acquireDisplayAssertion() {
        guard displayAssertionID == 0 else { return }
        var id: IOPMAssertionID = 0
        let kr = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Methamphetamine: keep display pipeline active (backlight off) for CUA" as CFString,
            &id
        )
        if kr == kIOReturnSuccess {
            displayAssertionID = id
        }
    }

    private func releaseDisplayAssertion() {
        guard displayAssertionID != 0 else { return }
        IOPMAssertionRelease(displayAssertionID)
        displayAssertionID = 0
    }

    // MARK: - Status Bar Icon & Menu

    private func statusSummaryText() -> String {
        let powerText = onAC ? "AC Power" : "Battery \(batteryPct)%"
        if !daemon.connected {
            return "Daemon Disconnected · \(powerText)"
        }
        if sleepDisabled {
            if let until = overrideUntil {
                if until == 0 {
                    return "Awake Indefinitely · \(powerText)"
                }
                let t = DateFormatter.localizedString(from: Date(timeIntervalSince1970: until), dateStyle: .none, timeStyle: .short)
                return "Awake Until \(t) · \(powerText)"
            }
            if waitForT3 && activeT3Runs > 0 {
                let s = activeT3Runs == 1 ? "1 T3 run" : "\(activeT3Runs) T3 runs"
                return "Staying Awake (\(s)) · \(powerText)"
            }
            return "Staying Awake · \(powerText)"
        }
        if !onAC && batteryPct < 10 {
            return "Low Battery Sleep · \(powerText)"
        }
        return "Sleep Allowed · \(powerText)"
    }

    private func refreshIcon() {
        statusItem.button?.image = menuBarIcon.image(awake: sleepDisabled)
        statusItem.button?.toolTip = statusSummaryText()
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()

        // Refresh live power & T3 snapshot before rendering menu
        let p = sys.readPowerState()
        onAC = p.onAC
        batteryPct = p.batteryPct
        if waitForT3 { activeT3Runs = t3.runningTurnCount() }
        reconcile(reason: "menu-open")

        // Header status
        let head = NSMenuItem(title: statusSummaryText(), action: nil, keyEquivalent: "")
        head.isEnabled = false
        m.addItem(head)
        m.addItem(.separator())

        // Section 1: Lid-close behavior (4 clean, mutually exclusive choices)
        m.addItem(.sectionHeader(title: "On Lid Close"))
        for mode in LidMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (lidMode == mode) ? .on : .off
            m.addItem(item)
        }

        m.addItem(.separator())

        // Section 2: Dynamic rules
        m.addItem(.sectionHeader(title: "Rules"))

        let acRule = NSMenuItem(title: "Only When Plugged In", action: #selector(toggleOnlyWhenPluggedIn), keyEquivalent: "")
        acRule.target = self
        acRule.state = onlyWhenPluggedIn ? .on : .off
        m.addItem(acRule)

        if t3.isAvailable {
            let t3Title = activeT3Runs > 0 ? "Keep Awake for T3 (\(activeT3Runs) running)" : "Keep Awake for T3 Threads"
            let t3Rule = NSMenuItem(title: t3Title, action: #selector(toggleWaitForT3), keyEquivalent: "")
            t3Rule.target = self
            t3Rule.state = waitForT3 ? .on : .off
            m.addItem(t3Rule)
        }

        let keepItem = NSMenuItem(title: "Timed Override", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let durations: [(String, Int)] = [
            ("Off", -1),
            ("30 Minutes", 30),
            ("1 Hour", 60),
            ("2 Hours", 120),
            ("4 Hours", 240),
            ("8 Hours", 480),
            ("Indefinitely", 0),
        ]
        for (idx, (label, mins)) in durations.enumerated() {
            if idx == 1 { sub.addItem(.separator()) }
            let subItem = NSMenuItem(title: label, action: #selector(selectOverride(_:)), keyEquivalent: "")
            subItem.target = self
            subItem.tag = mins
            if mins == -1 {
                subItem.state = !hasActiveTimerOverride() ? .on : .off
            } else {
                subItem.state = (hasActiveTimerOverride() && overrideMinutesTag == mins) ? .on : .off
            }
            sub.addItem(subItem)
        }
        keepItem.submenu = sub
        keepItem.state = hasActiveTimerOverride() ? .on : .off
        m.addItem(keepItem)

        m.addItem(.separator())

        let iconItem = NSMenuItem(title: "Menu Bar Icon", action: nil, keyEquivalent: "")
        let iconSub = NSMenu()
        for icon in MenuBarIcon.allCases {
            let subItem = NSMenuItem(title: icon.title, action: #selector(selectIcon(_:)), keyEquivalent: "")
            subItem.target = self
            subItem.representedObject = icon.rawValue
            subItem.image = icon.image(awake: true, forMenu: true)
            subItem.state = (menuBarIcon == icon) ? .on : .off
            iconSub.addItem(subItem)
        }
        iconItem.submenu = iconSub
        m.addItem(iconItem)

        let quitItem = NSMenuItem(title: "Quit Methamphetamine", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        m.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func selectIcon(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let icon = MenuBarIcon(rawValue: raw) else { return }
        menuBarIcon = icon
        refreshIcon()
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = LidMode(rawValue: raw) else { return }
        lidMode = mode
        if mode == .sleep {
            // Explicitly picking Sleep also clears any manual Timed Override
            overrideUntil = nil
            overrideMinutesTag = nil
            overrideTimer?.invalidate()
            overrideTimer = nil
        }
        reconcile(reason: "mode-selected")
    }

    @objc private func toggleOnlyWhenPluggedIn() {
        onlyWhenPluggedIn.toggle()
        reconcile(reason: "toggle-ac-rule")
    }

    @objc private func toggleWaitForT3() {
        waitForT3.toggle()
        updateT3Timer()
        reconcile(reason: "toggle-t3-rule")
    }

    @objc private func selectOverride(_ sender: NSMenuItem) {
        if sender.tag == -1 {
            overrideUntil = nil
            overrideMinutesTag = nil
            overrideTimer?.invalidate()
            overrideTimer = nil
        } else if sender.tag == 0 {
            overrideUntil = 0
            overrideMinutesTag = 0
            overrideTimer?.invalidate()
            overrideTimer = nil
        } else {
            overrideUntil = Date().timeIntervalSince1970 + TimeInterval(sender.tag * 60)
            overrideMinutesTag = sender.tag
            scheduleOverrideExpiry()
        }
        reconcile(reason: "override-selected")
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
private let controller = AppController()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
