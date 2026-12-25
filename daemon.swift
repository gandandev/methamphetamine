import Foundation
import IOKit
import SystemConfiguration

// methamphetamined — tiny root helper for Methamphetamine.app
// Listens on /var/run/methamphetamine.sock (root:staff 0660), verifies peer UID
// matches the active console user (or root), applies `pmset -a disablesleep 0|1`
// or `pmset sleepnow`, and auto-restores disablesleep=0 on client exit/crash.

let sockPath = "/var/run/methamphetamine.sock"
let staffGID: gid_t = 20 // staff

func activeConsoleUID() -> uid_t? {
    var uid: uid_t = 0
    guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil else { return nil }
    return uid
}

func isAuthorizedPeer(_ fd: Int32) -> Bool {
    var euid: uid_t = 0
    var egid: gid_t = 0
    guard getpeereid(fd, &euid, &egid) == 0 else { return false }
    if euid == 0 { return true }
    if let consoleUID = activeConsoleUID(), euid == consoleUID { return true }
    return false
}

func currentSleepDisabled() -> Int32 {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0 else { return 0 }
    defer { IOObjectRelease(root) }
    if let prop = IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber {
        return prop.boolValue ? 1 : 0
    }
    return 0
}

@discardableResult
func runPmset(_ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    } catch {
        return -1
    }
}

func setSleepDisabled(_ want: Int32) -> Int32 {
    if currentSleepDisabled() != want {
        _ = runPmset(["-a", "disablesleep", String(want)])
    }
    return currentSleepDisabled()
}

func writeAll(_ fd: Int32, _ text: String) {
    let bytes = Array(text.utf8)
    _ = bytes.withUnsafeBytes { ptr in
        Darwin.write(fd, ptr.baseAddress, ptr.count)
    }
}

// Always start in a clean sleep-allowed state
_ = setSleepDisabled(0)
signal(SIGPIPE, SIG_IGN)

func makeShutdownSource(_ sig: Int32) -> DispatchSourceSignal {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
    src.setEventHandler {
        _ = setSleepDisabled(0)
        unlink(sockPath)
        exit(0)
    }
    src.resume()
    return src
}
let termSource = makeShutdownSource(SIGTERM)
let intSource = makeShutdownSource(SIGINT)

unlink(sockPath)
let serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
guard serverFD >= 0 else {
    fputs("methamphetamined: socket() failed: \(errno)\n", stderr)
    exit(1)
}

var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(sockPath.utf8)
withUnsafeMutableBytes(of: &addr.sun_path) { raw in
    for i in 0..<min(pathBytes.count, raw.count - 1) {
        raw[i] = pathBytes[i]
    }
}

let bindRes = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard bindRes == 0 else {
    fputs("methamphetamined: bind() failed: \(errno)\n", stderr)
    exit(1)
}

chown(sockPath, 0, staffGID)
chmod(sockPath, 0o660)

guard listen(serverFD, 4) == 0 else {
    fputs("methamphetamined: listen() failed: \(errno)\n", stderr)
    exit(1)
}

while true {
    let clientFD = accept(serverFD, nil, nil)
    if clientFD < 0 {
        if errno == EINTR { continue }
        usleep(100_000)
        continue
    }

    guard isAuthorizedPeer(clientFD) else {
        close(clientFD)
        continue
    }

    var buf = [UInt8](repeating: 0, count: 256)
    var pending = ""
    while true {
        let n = read(clientFD, &buf, buf.count)
        if n <= 0 { break }
        if let chunk = String(bytes: buf[0..<n], encoding: .utf8) {
            pending += chunk
        }
        while let nl = pending.firstIndex(of: "\n") {
            let line = pending[..<nl].trimmingCharacters(in: .whitespacesAndNewlines)
            pending.removeSubrange(...nl)
            switch line {
            case "1":
                let cur = setSleepDisabled(1)
                writeAll(clientFD, "ok \(cur)\n")
            case "0":
                let cur = setSleepDisabled(0)
                writeAll(clientFD, "ok \(cur)\n")
            case "sleepnow":
                _ = setSleepDisabled(0)
                writeAll(clientFD, "ok 0\n")
                _ = runPmset(["sleepnow"])
            case "status":
                let cur = currentSleepDisabled()
                writeAll(clientFD, "ok \(cur)\n")
            default:
                writeAll(clientFD, "err\n")
            }
        }
    }

    close(clientFD)
    // Client quit or crashed — always restore sleep so Mac never gets stuck awake
    _ = setSleepDisabled(0)
}
