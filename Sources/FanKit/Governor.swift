import Foundation

public protocol FanHardware: AnyObject {
    func fans() -> [Fan]
    /// nil: could not be read.
    func isManual(_ fan: Int) -> Bool?
    func setManual(_ fan: Int, _ on: Bool) -> Bool
    func setTarget(_ fan: Int, _ rpm: Float) -> Bool
    /// The hottest CPU core, °C; nil when no sensor answers.
    func hottest() -> Float?
}

/// The real thing. Mode key first, then the target (checked on an M1 Pro, macOS 26.7).
public final class SMCFans: FanHardware {
    private let smc: SMC
    // Both are remembered only once the SMC has really answered: one failed read must not stick.
    private var knownSensors: [String] = []
    private var knownSuffix: String?

    private var sensors: [String] {
        if knownSensors.isEmpty {
            knownSensors = smc.keys().filter { $0.hasPrefix("Tp") || $0.hasPrefix("Te") || $0.hasPrefix("Tf") }
        }
        return knownSensors
    }

    /// "F0Md" on M1–M4, "F0md" on newer Macs.
    private var modeSuffix: String {
        if knownSuffix == nil { knownSuffix = ["Md", "md"].first { smc.byte("F0\($0)") != nil } }
        return knownSuffix ?? "Md"
    }

    public init(_ smc: SMC) { self.smc = smc }
    public func fans() -> [Fan] { smc.fans() }
    public func isManual(_ fan: Int) -> Bool? { smc.byte("F\(fan)\(modeSuffix)").map { $0 == 1 } }
    public func setManual(_ fan: Int, _ on: Bool) -> Bool { smc.setByte("F\(fan)\(modeSuffix)", on ? 1 : 0) }
    public func setTarget(_ fan: Int, _ rpm: Float) -> Bool { smc.setFloat("F\(fan)Tg", rpm) }
    public func hottest() -> Float? { sensors.compactMap { smc.float($0) }.filter { $0 > 0 && $0 < 150 }.max() }
}

/// When the fans may be held at a speed, and when they go back to macOS: the owner leaves or falls
/// silent (also across sleep), or the CPU temperature can't be read. An overheating CPU gets full speed
/// instead: macOS, keeping things quiet, may run the fans slower than the user did.
public final class FanGovernor {
    public enum Reason: String { case none, overheat, timeout, sensors, refused }

    public static let silence: TimeInterval = 15
    /// Under a heavy build macOS itself lets an M1 Pro core reach 102.
    public static let hot: Float = 105
    static let strikesAllowed = 3
    static let sampleEvery: TimeInterval = 1.9

    private let hardware: FanHardware
    public private(set) var percent: Int?       // nil: macOS is in charge
    public private(set) var reason = Reason.none
    public private(set) var owner: Int32?
    private var heardAt: TimeInterval = 0
    private var held = Set<Int>()   // fans we took, even if the SMC stops listing them
    private var sampledAt = -TimeInterval.infinity
    private var hotStrikes = 0
    private var blindStrikes = 0
    /// A write that hands the fans back failed; tick() tries again.
    public private(set) var releasePending = false

    public init(_ hardware: FanHardware) { self.hardware = hardware }

    /// `now` must keep counting while the Mac sleeps.
    public func set(_ value: Int, owner: Int32, now: TimeInterval) {
        guard hardware.hottest() != nil else { return release(.sensors) }
        if percent == nil { hotStrikes = 0; blindStrikes = 0 }
        percent = min(max(value, 0), 100)
        self.owner = owner
        heardAt = now
        reason = .none
        if !apply() { release(.refused) }
    }

    public func heard(from client: Int32, now: TimeInterval) { if client == owner { heardAt = now } }

    public func left(_ client: Int32) { if client == owner { release(.none) } }

    public func release(_ why: Reason) {
        percent = nil
        owner = nil
        reason = why
        releasePending = !handBack()
    }

    public func tick(now: TimeInterval) {
        guard let percent = percent else {
            if releasePending { releasePending = !handBack() }
            return
        }
        if now - heardAt > FanGovernor.silence { return release(.timeout) }
        // Commands wake the loop too; strikes count seconds, not wake-ups.
        guard now - sampledAt >= FanGovernor.sampleEvery else { return }
        sampledAt = now
        guard let t = hardware.hottest() else {
            blindStrikes += 1
            if blindStrikes >= FanGovernor.strikesAllowed { release(.sensors) }
            return
        }
        blindStrikes = 0
        hotStrikes = t >= FanGovernor.hot ? hotStrikes + 1 : 0
        if hotStrikes >= FanGovernor.strikesAllowed && percent < 100 {
            self.percent = 100
            reason = .overheat
            if !apply() { release(.refused) }
            return
        }
        // macOS took a fan back by itself: ask again.
        if hardware.fans().contains(where: { hardware.isManual($0.id) != true }), !apply() { release(.refused) }
    }

    private func apply() -> Bool {
        let fans = hardware.fans()
        guard !fans.isEmpty, let percent = percent else { return false }
        for fan in fans {
            held.insert(fan.id)
            if hardware.isManual(fan.id) != true, !hardware.setManual(fan.id, true) { return false }
            guard hardware.setTarget(fan.id, fan.target(percent: percent)) else { return false }
        }
        return true
    }

    /// Every fan is tried even when one refuses.
    private func handBack() -> Bool {
        var ok = true
        for fan in held.union(hardware.fans().map(\.id)) {
            if hardware.isManual(fan) == false || hardware.setManual(fan, false) { held.remove(fan) } else { ok = false }
        }
        return ok
    }
}
