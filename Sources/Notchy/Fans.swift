import AppKit
import CryptoKit
import FanKit
import Security
import SwiftUI

// Fan speed in the System tab. Reading needs no rights (SystemMonitor); setting goes through a small root
// helper that the user installs from here. While the fans are held, the app pings the helper: if Notchy
// quits, hangs or the Mac sleeps, the helper gives the fans back to macOS.

final class FanControl: ObservableObject {
    enum Helper { case missing, outdated, ready }

    @Published private(set) var helper = Helper.missing
    @Published private(set) var percent: Int?      // nil: macOS is in charge
    @Published private(set) var installing = false
    @Published private(set) var problem = ""
    @Published private(set) var installError = ""   // apart from `problem`: status replies clear that one

    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var buffer = ""
    private var ping: DispatchSourceTimer?
    private var activity: NSObjectProtocol?
    private var wanted: Int?                       // the latest slider value not sent yet
    private var sendPending = false

    /// A test instance (NOTCHY_HOME) never reaches the real fans, only a simulated helper.
    private let isTest = ProcessInfo.processInfo.environment["NOTCHY_HOME"] != nil
    private let testSocket = ProcessInfo.processInfo.environment["NOTCHY_FAN_SOCKET"]
    private var socketPath: String { isTest ? testSocket ?? "" : FanLink.socket }
    private var installed: Bool { isTest ? testSocket != nil : FileManager.default.fileExists(atPath: FanLink.installed) }

    init() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            if self?.percent != nil { self?.auto() }
        }
        connect()
    }

    func set(_ value: Int) {
        percent = value   // the slider follows the pointer; the helper's answer corrects it
        problem = ""
        installError = ""
        wanted = value
        guard !sendPending else { return }
        sendPending = true
        // A drag gives dozens of values a second; the fans need a few.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self = self else { return }
            self.sendPending = false
            guard let value = self.wanted else { return }
            self.wanted = nil
            self.send(.set(value))
        }
    }

    func auto() {
        wanted = nil
        problem = ""
        installError = ""
        percent = nil
        send(.auto)
    }

    // MARK: Connection

    /// launchd may need a moment to start a helper that was just installed.
    private func connect(retries: Int) {
        connect()
        guard fd < 0, retries > 0, installed else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.connect(retries: retries - 1) }
    }

    func connect() {
        guard installed else {
            disconnect()
            helper = .missing
            return
        }
        guard fd < 0 else { return }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        guard FanLink.withAddress(socketPath, { Darwin.connect(s, $0, $1) }) == 0 else {
            close(s)
            helper = .outdated   // installed but silent: installing again repairs it
            return
        }
        FanLink.prepare(s)
        fd = s
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: .main)
        src.setEventHandler { [weak self] in self?.receive() }
        src.setCancelHandler { close(s) }
        source = src
        src.resume()
        send(.status)
    }

    private func disconnect() {
        source?.cancel()
        source = nil
        fd = -1
        buffer = ""
        percent = nil
        updatePing()
    }

    private func send(_ command: FanLink.Command) {
        if fd < 0 { connect() }
        guard fd >= 0, FanLink.send(command.line, to: fd) else {
            disconnect()
            if case .set = command { problem = L.t("The fan helper doesn't answer", "Служба не отвечает") }
            return
        }
    }

    private func receive() {
        guard fd >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: 512)
        let n = read(fd, &chunk, chunk.count)
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard n > 0 else {
            log("[fans] helper went away")
            return disconnect()
        }
        buffer += String(decoding: chunk[0..<n], as: UTF8.self)
        while let end = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<end])
            buffer.removeSubrange(...end)
            if let status = FanLink.Status(line) { apply(status) }
        }
    }

    private func apply(_ s: FanLink.Status) {
        let now: Helper = s.version == FanLink.version ? .ready : .outdated
        if helper != now { helper = now }
        guard wanted == nil else { return }   // the pointer is ahead of this answer
        if percent != s.percent { percent = s.percent }
        let text = FanControl.explain(s.reason)
        if problem != text { problem = text }
        updatePing()
    }

    private static func explain(_ reason: FanGovernor.Reason) -> String {
        switch reason {
        case .none, .timeout: return ""
        case .overheat: return L.t("Too hot: full speed", "Перегрев: включён максимум")
        case .sensors: return L.t("No temperature sensors", "Нет датчиков температуры")
        case .refused: return L.t("This Mac refused", "Этот Mac не разрешил")
        }
    }

    private func updatePing() {
        if percent == nil {
            ping?.cancel()
            ping = nil
            if let a = activity { ProcessInfo.processInfo.endActivity(a) }
            activity = nil
        } else if ping == nil {
            // On the main queue on purpose: a hung app stops pinging. Unlike a Timer it runs while a menu is open.
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
            timer.setEventHandler { [weak self] in self?.send(.ping) }
            timer.resume()
            ping = timer
            // App Nap would delay the pings past the helper's patience.
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Holding the fan speed")
        }
    }

    // MARK: Installing

    func install() {
        let tool = Bundle.main.bundlePath + "/Contents/Helpers/NotchyFanHelper"
        guard let data = FileManager.default.contents(atPath: tool) else { return }
        let sum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        run(["install", tool, String(getuid()), sum])
    }

    func uninstall() { run(["uninstall"]) }

    /// The bundle on disk is still the code that is running. Any program of the user can write to
    /// /Applications/Notchy.app, and what goes to the administrator shell must not be its work.
    static func bundleIntact() -> Bool {
        var me: SecCode?, onDisk: SecStaticCode?, mine: SecStaticCode?, requirement: SecRequirement?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me = me,
              SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine = mine,
              SecCodeCheckValidity(me, [], nil) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(mine, [], &requirement) == errSecSuccess, let requirement = requirement,
              SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &onDisk) == errSecSuccess, let onDisk = onDisk
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        return SecStaticCodeCheckValidity(onDisk, flags, requirement) == errSecSuccess
    }

    /// macOS shows its own password dialog; Notchy never sees the password. The script goes in as text and the
    /// helper with its checksum, both read before the check, so changing the files later changes nothing.
    private func run(_ arguments: [String]) {
        guard !isTest, !installing, let path = Bundle.main.path(forResource: "fan-helper", ofType: "sh"),
              let script = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        guard FanControl.bundleIntact() else {
            log("[fans] the app's files differ from the running app, not asking for the password")
            installError = L.t("Notchy was changed on disk: reinstall it", "Файлы Notchy изменены: переустановите")
            return
        }
        installing = true
        installError = ""
        let prompt = arguments[0] == "install"
            ? L.t("Notchy installs a helper that sets fan speed.", "Notchy установит службу, которая меняет скорость вентиляторов.")
            : L.t("Notchy removes its fan helper.", "Notchy удалит свою службу вентиляторов.")
        let source = """
        on run argv
            set cmd to "/bin/sh"
            repeat with a in rest of argv
                set cmd to cmd & " " & quoted form of (a as text)
            end repeat
            do shell script cmd with prompt (item 1 of argv) with administrator privileges
        end run
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source, prompt, "-c", script, "fan-helper.sh"] + arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.terminationHandler = { [weak self] p in
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {   // the helper opens its socket
                guard let self = self else { return }
                self.installing = false
                log("[fans] \(arguments[0]): \(p.terminationStatus) \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
                if p.terminationStatus != 0 {
                    // -128: the user pressed Cancel. The old helper may still hold the fans: leave the connection.
                    if !text.contains("-128") { self.installError = L.t("Failed, see the log", "Ошибка, см. лог") }
                    self.connect()
                    return
                }
                self.disconnect()
                self.connect(retries: arguments[0] == "install" ? 10 : 0)
            }
        }
        do { try process.run() } catch {
            installing = false
            log("[fans] osascript: \(error.localizedDescription)")
        }
    }
}

// MARK: - Views

struct FanRow: View {
    @ObservedObject var control: FanControl
    let fans: [Fan]

    private var speeds: String { fans.map { String(Int($0.rpm.rounded())) }.joined(separator: " · ") }
    private var problem: String { control.installError.isEmpty ? control.problem : control.installError }
    private var current: Int { fans.map(\.percent).reduce(0, +) / max(fans.count, 1) }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "fanblades").font(.system(size: 13, weight: .medium)).foregroundColor(.white.opacity(0.6))
            VStack(alignment: .leading, spacing: 1) {
                Text(problem.isEmpty ? L.t("Fans, rpm", "Вентиляторы, об/мин") : problem)
                    .font(.system(size: 10.5))
                    .foregroundColor(problem.isEmpty ? .white.opacity(0.45) : usageColor(70))
                Text(speeds).font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundColor(.white)
            }
            .lineLimit(1)
            .frame(width: 150, alignment: .leading)
            if control.helper == .ready {
                SmallToggle(title: L.t("Auto", "Авто"), selected: control.percent == nil) { control.auto() }
                FanSlider(percent: control.percent, current: current) { control.set($0) }
                Text("\(control.percent ?? current)%")
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundColor(.white.opacity(control.percent == nil ? 0.4 : 1))
                    .frame(width: 38, alignment: .trailing)
                SmallToggle(title: L.t("Max", "Макс"), selected: control.percent == 100) { control.set(100) }
            } else {
                Spacer(minLength: 0)
                SmallToggle(title: control.installing ? L.t("Waiting for the password…", "Жду пароль…")
                                : control.helper == .outdated ? L.t("Update fan control…", "Обновить управление…")
                                : L.t("Turn on fan control…", "Включить управление…"),
                            selected: true) { control.install() }
                    .disabled(control.installing)
            }
        }
        .frame(height: 32)
    }
}

/// Dim and following the real speed while macOS is in charge; a touch takes over.
struct FanSlider: View {
    let percent: Int?
    let current: Int
    let onChange: (Int) -> Void

    var body: some View {
        GeometryReader { geo in
            let knob: CGFloat = 14
            let room = max(geo.size.width - knob, 1)
            let x = room * CGFloat(percent ?? current) / 100
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12)).frame(height: 5)
                Capsule().fill(Color.white.opacity(percent == nil ? 0.25 : 0.85)).frame(width: x + knob / 2, height: 5)
                Circle().fill(Color(white: percent == nil ? 0.55 : 1)).frame(width: knob, height: knob).offset(x: x)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let v = Int((min(max((g.location.x - knob / 2) / room, 0), 1) * 100).rounded())
                if v != percent { onChange(v) }
            })
        }
        .frame(height: 22)
        .accessibilityElement()
        .accessibilityLabel(L.t("Fan speed", "Скорость вентиляторов"))
        .accessibilityValue("\(percent ?? current)%")
        .accessibilityAdjustableAction { direction in
            let v = percent ?? current
            onChange(min(max(direction == .increment ? v + 10 : v - 10, 0), 100))
        }
    }
}
