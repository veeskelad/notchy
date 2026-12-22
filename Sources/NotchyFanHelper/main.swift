import FanKit
import Foundation

// Runs as root under launchd and holds the fans at a speed while Notchy asks for it. It takes a percentage
// of the maker's own range and nothing else: no SMC keys, no paths, no commands. FanGovernor decides when
// the fans go back to macOS. launchd restarts it after a crash, and every start hands the fans back first.
//
//   NotchyFanHelper --uid 501                      serve that user (the launchd job)
//   NotchyFanHelper --uid 501 --simulate SOCKET    made-up fans, for tests; needs no root
//   NotchyFanHelper --probe                        print what the SMC says, change nothing; needs no root

func say(_ s: String) { print("\(ISO8601DateFormatter().string(from: Date())) \(s)"); fflush(stdout) }
func fail(_ s: String) -> Never { say(s); exit(1) }

final class SimulatedFans: FanHardware {
    private var manual = [false, false]
    private var target: [Float] = [2310, 2502]
    func fans() -> [Fan] {
        [Fan(id: 0, rpm: target[0], low: 1200, high: 5779), Fan(id: 1, rpm: target[1], low: 1200, high: 6241)]
    }
    func isManual(_ fan: Int) -> Bool? { manual[fan] }
    func setManual(_ fan: Int, _ on: Bool) -> Bool { manual[fan] = on; say("fan\(fan) manual=\(on)"); return true }
    func setTarget(_ fan: Int, _ rpm: Float) -> Bool { target[fan] = rpm; say("fan\(fan) target=\(Int(rpm))"); return true }
    func hottest() -> Float? { 60 }
}

let args = CommandLine.arguments
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
if args.contains("--probe") {
    guard let smc = SMC() else { fail("no SMC") }
    let real = SMCFans(smc)
    for f in real.fans() {
        print("fan\(f.id) \(Int(f.rpm)) rpm of \(Int(f.low))-\(Int(f.high)), \(real.isManual(f.id).map { $0 ? "manual" : "auto" } ?? "mode unreadable")")
    }
    print("hottest core \(real.hottest().map { String(format: "%.1f", $0) } ?? "unreadable")")
    exit(0)
}
guard let uidText = option("--uid"), let allowed = uid_t(uidText) else { fail("usage: --uid UID [--simulate SOCKET]") }
let simulated = option("--simulate")
let path = simulated ?? FanLink.socket

let hardware: FanHardware
if simulated != nil {
    hardware = SimulatedFans()
} else {
    guard geteuid() == 0 else { fail("needs root") }
    guard let smc = SMC() else { fail("no SMC") }
    hardware = SMCFans(smc)
}
let governor = FanGovernor(hardware)
governor.release(.none)   // whatever a crashed run left behind

var stopping: sig_atomic_t = 0
for s in [SIGTERM, SIGINT, SIGHUP] { signal(s) { _ in stopping = 1 } }
signal(SIGPIPE, SIG_IGN)

/// Counts through sleep, so waking up looks like a long silence.
func now() -> TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

unlink(path)
let listener = socket(AF_UNIX, SOCK_STREAM, 0)
let mask = umask(0o177)
guard listener >= 0, FanLink.withAddress(path, { bind(listener, $0, $1) }) == 0 else { fail("bind: \(String(cString: strerror(errno)))") }
umask(mask)
if simulated == nil { chown(path, allowed, 0) }
guard listen(listener, 8) == 0 else { fail("listen: \(String(cString: strerror(errno)))") }
FanLink.prepare(listener)

var clients: [Int32: [UInt8]] = [:]   // descriptor → an unfinished line
var answered: Int32 = -1              // has the new status already, as the reply to its own command
var told = FanLink.Status(percent: nil, reason: .none)
say("ready, version \(FanLink.version), fans \(hardware.fans().count)")

func status() -> FanLink.Status { FanLink.Status(percent: governor.percent, reason: governor.reason) }

func drop(_ fd: Int32) {
    guard clients.removeValue(forKey: fd) != nil else { return }
    governor.left(fd)
    close(fd)
}

func accept() {
    let fd = Darwin.accept(listener, nil, nil)
    guard fd >= 0 else { return }
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == allowed, clients.count < 8 else { close(fd); return }
    FanLink.prepare(fd)
    clients[fd] = []
}

func receive(_ fd: Int32) {
    var chunk = [UInt8](repeating: 0, count: 256)
    let n = read(fd, &chunk, chunk.count)
    if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
    guard n > 0, var pending = clients[fd] else { return drop(fd) }
    pending += chunk[0..<n]
    while let end = pending.firstIndex(of: 10) {
        let line = String(decoding: pending[..<end], as: UTF8.self)
        pending.removeSubrange(...end)
        guard let command = FanLink.Command(line) else { return drop(fd) }
        governor.heard(from: fd, now: now())
        switch command {
        case .status, .ping: break
        case .auto: governor.release(.none)
        case .set(let percent): governor.set(percent, owner: fd, now: now())
        }
        guard FanLink.send(status().line, to: fd) else { return drop(fd) }
        answered = fd
    }
    guard pending.count < 64 else { return drop(fd) }
    clients[fd] = pending
}

while stopping == 0 {
    answered = -1
    var fds = ([listener] + clients.keys).map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
    // Asleep until someone calls, unless the fans are held.
    let busy = governor.percent != nil || governor.releasePending
    let ready = poll(&fds, nfds_t(fds.count), busy ? 2000 : -1)
    if ready < 0 && errno != EINTR { break }
    if ready > 0 {
        for p in fds where p.revents != 0 { p.fd == listener ? accept() : receive(p.fd) }
    }
    let before = status()
    if busy { governor.tick(now: now()) }
    if status() != before { answered = -1 }
    let current = status()
    if current != told {
        if (current.percent == nil) != (told.percent == nil) || current.reason != told.reason {
            say(current.percent.map { "manual \($0)%" } ?? "auto (\(current.reason.rawValue))")
        }
        told = current
        for fd in Array(clients.keys) where fd != answered && !FanLink.send(current.line, to: fd) { drop(fd) }
    }
}
governor.release(.none)
for _ in 0..<10 where governor.releasePending { usleep(100_000); governor.tick(now: now()) }
unlink(path)
say("stopped, fans \(governor.releasePending ? "NOT " : "")handed back")
