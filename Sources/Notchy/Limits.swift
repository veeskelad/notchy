import Foundation

// Usage limits for the notch wings.
//   Claude  the account's limits from Claude Code itself (SDK control request `get_usage`),
//           asked whenever a session is active; also the status line's `rate_limits`, written to
//           ~/Library/Application Support/Notchy/limits-claude.json (see README, "Limits"). Every session
//           writes that one file, whichever account it runs under: its `config_dir` says whose it is.
//           More Claude accounts (`claude_accounts` in config.json): each signed in under its own
//           CLAUDE_CONFIG_DIR, asked the same way with that directory.
//           Claude Code also keeps the endpoint's last answer in `<config>/.claude.json`
//           (`cachedUsageUtilization`), whichever process of that account got it: read with no network.
//           When the endpoint answers 429 for a while, that is the freshest anyone has.
//   Codex   the account's limits from Codex's own app server (`codex app-server`,
//           `account/rateLimits/read`: current for the whole account, whatever device used it);
//           without it, the latest `token_count` event in ~/.codex/sessions/**/rollout-*.jsonl.
// Windows are labelled by their length, not by position: on some plans Codex's
// "primary" window is the weekly one.

struct LimitWindow: Hashable {
    let minutes: Int
    let used: Double          // 0...100
    let resetsAt: Date?

    var label: String {
        switch minutes {
        case 300: return L.t("5 h", "5 ч")
        case 10080: return L.t("Week", "Неделя")
        case let m where m % 1440 == 0: return L.t("\(m / 1440) d", "\(m / 1440) д")
        default: return L.t("\(max(1, minutes / 60)) h", "\(max(1, minutes / 60)) ч")
        }
    }
}

struct ProviderLimits: Equatable {
    var windows: [LimitWindow] = []
    var updated: Date?
    var plan = ""

    var isEmpty: Bool { windows.isEmpty }
}

/// Another Claude account, signed in under its own config directory (config.json `claude_accounts`).
struct ClaudeAccount: Equatable {
    let name: String
    let configDir: String
    /// This account, not the CLI's own, fills the rim around the notch.
    var rim = false
}

struct AccountLimits: Equatable {
    let name: String
    var limits = ProviderLimits()
    var rim = false

    /// The window closest to its limit: what one row in the panel shows.
    var fullest: LimitWindow? { limits.windows.max { $0.used < $1.used } }
}

struct LimitsSnapshot: Equatable {
    var claude = ProviderLimits()
    var codex = ProviderLimits()
    /// The other Claude accounts, in config order; an account with no data yet is still listed.
    var accounts: [AccountLimits] = []
    /// The CLI's own account in the panel once there are others (config.json `claude_name`).
    var claudeName = ""
    /// What the rim shows for Claude: the fullest window of the account marked `rim` (the one its panel row
    /// shows: a spent week with an empty 5 h must not look like room), else the CLI's own shortest.
    var rimWindow: LimitWindow? {
        if let account = accounts.first(where: { $0.rim }) { return account.fullest }
        return claude.windows.first
    }
    /// With an account marked `rim` and Codex off, the CLI's own account takes the rim's other half.
    var rimSplit: Bool { accounts.contains { $0.rim } }
    /// The CLI's own half of a split rim: its fullest window, like its row in the panel.
    var rimSplitWindow: LimitWindow? { claude.windows.max { $0.used < $1.used } }
    var hasData: Bool { !claude.isEmpty || !codex.isEmpty || accounts.contains { !$0.limits.isEmpty } }
}

final class LimitsStore {
    var onChange: ((LimitsSnapshot) -> Void)?
    private(set) var snapshot = LimitsSnapshot()
    private var timer: Timer?

    private let claudeFile = "\(Paths.supportDir)/limits-claude.json"
    private let codexRoot = "\(Paths.home)/.codex/sessions"
    private let probes: [String: AccountProbe]
    private let accounts: [ClaudeAccount]
    private var live: [String: ProviderLimits] = [:]
    private var askedAt: [String: Date] = [:]
    private var caches: [String: UsageCache] = [:]
    /// `.claude.json` of the config directories the status line names: whose sign-in each one holds.
    private var dirCaches: [String: UsageCache] = [:]
    /// After the CLI gave nothing (the endpoint's 429 lasts up to an hour): no new process before this.
    private var holdUntil: [String: Date] = [:]
    /// Codex limits off (Settings): no app-server, no session logs, nothing shown.
    var codexEnabled = true {
        didSet {
            guard codexEnabled != oldValue else { return }
            live["codex"] = nil
            refresh()
        }
    }

    init(codexPath: String, claudePath: String, accounts: [ClaudeAccount] = [], claudeName: String = "") {
        snapshot.claudeName = claudeName
        var probes: [String: AccountProbe] = [:]
        probes["codex"] = AccountProbe.codex(path: codexPath)
        probes["claude"] = AccountProbe.claude(path: claudePath)
        caches["claude"] = UsageCache(path: UsageCache.path(configDir: ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]))
        for account in accounts {
            probes[LimitsStore.key(account)] = AccountProbe.claude(path: claudePath, account: account)
            caches[LimitsStore.key(account)] = UsageCache(path: UsageCache.path(configDir: account.configDir))
        }
        self.probes = probes
        self.accounts = accounts
    }

    private static func key(_ account: ClaudeAccount) -> String { "claude:\(account.name)" }

    func start() {
        guard timer == nil else { return }
        refresh()
        // A refresh before onChange was set (codexEnabled = false in init) already holds the snapshot, so
        // the one above sees no change: hand it over anyway, or the notch shows no Claude limits.
        onChange?(snapshot)
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// The limits are about to be shown: bring them up to date if they are more than a minute old.
    func refreshSoon() {
        ask("claude", ifOlderThan: 60)
        for account in accounts { ask(LimitsStore.key(account), ifOlderThan: 60) }
        if codexEnabled { ask("codex", ifOlderThan: 60) }
    }

    /// Some Claude Code session (terminal or IDE) did something: its usage may have moved.
    /// Which account the session uses isn't known here, so every Claude account is asked.
    func claudeActive() {
        ask("claude", ifOlderThan: 120)
        for account in accounts { ask(LimitsStore.key(account), ifOlderThan: 120) }
    }

    func refresh() {
        // Claude has no background poll: it changes only when some session works (claudeActive).
        if codexEnabled { ask("codex", ifOlderThan: 300) }
        var next = snapshot
        let line = readStatusLine()
        func fromLine(_ key: String) -> ProviderLimits? { line?.owner == key ? line?.limits : nil }
        next.claude = LimitsStore.newer(LimitsStore.newer(live["claude"], fromLine("claude")), caches["claude"]?.read()) ?? ProviderLimits()
        next.codex = codexEnabled ? (LimitsStore.newer(live["codex"], readCodex()) ?? next.codex) : ProviderLimits()
        next.claude.windows = LimitsStore.expire(next.claude.windows)
        next.accounts = accounts.map { account in
            let key = LimitsStore.key(account)
            var limits = LimitsStore.newer(LimitsStore.newer(live[key], fromLine(key)), caches[key]?.read()) ?? ProviderLimits()
            limits.windows = LimitsStore.expire(limits.windows)
            return AccountLimits(name: account.name, limits: limits, rim: account.rim)
        }
        next.codex.windows = LimitsStore.expire(next.codex.windows)
        if next != snapshot {
            snapshot = next
            onChange?(next)
        }
    }

    private func ask(_ name: String, ifOlderThan seconds: TimeInterval) {
        guard let probe = probes[name] else { return }
        let now = Date()
        if let asked = askedAt[name], now.timeIntervalSince(asked) < seconds { return }
        // No refresh() from here: refresh() itself asks. The 15-second timer picks up the cache.
        if let hold = holdUntil[name], now < hold { return }
        // Another process of this account asked the endpoint a moment ago: its answer is in the cache.
        if let cached = caches[name]?.read()?.updated, now.timeIntervalSince(cached) < seconds { return }
        askedAt[name] = now
        probe.fetch { [weak self] limits in
            guard let self = self else { return }
            guard let limits = limits else {
                // The endpoint's 429 says how long to wait: ask once, right when that is over, so the
                // first question of the new window is ours. Without it, every 5 minutes. The cache fills the gap.
                self.holdUntil[name] = Date().addingTimeInterval(probe.retryAfter.map { $0 + 5 } ?? 300)
                self.refresh()
                return
            }
            self.holdUntil[name] = nil
            if limits.windows != self.live[name]?.windows {
                log("[limits] \(name) \(limits.plan): " + limits.windows.map { "\($0.label) \(LimitFormat.percent($0.used))" }.joined(separator: ", "))
            }
            self.live[name] = limits
            self.refresh()
        }
    }

    private static func newer(_ a: ProviderLimits?, _ b: ProviderLimits?) -> ProviderLimits? {
        guard let a = a else { return b }
        guard let b = b else { return a }
        return (a.updated ?? .distantPast) >= (b.updated ?? .distantPast) ? a : b
    }

    /// A window whose reset time has passed starts over at zero.
    private static func expire(_ windows: [LimitWindow]) -> [LimitWindow] {
        let now = Date()
        return windows.map { w in
            if let reset = w.resetsAt, reset < now { return LimitWindow(minutes: w.minutes, used: 0, resetsAt: nil) }
            return w
        }
    }

    // MARK: Claude

    /// The status line's limits and the account they belong to ("claude" or an account key);
    /// nil when they are some other account's.
    private func readStatusLine() -> (limits: ProviderLimits, owner: String)? {
        guard let data = FileManager.default.contents(atPath: claudeFile),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rl = json["rate_limits"] as? [String: Any]
        else { return nil }
        var result = ProviderLimits()
        for (key, minutes) in [("five_hour", 300), ("seven_day", 10080)] {
            guard let w = rl[key] as? [String: Any], let used = (w["used_percentage"] as? NSNumber)?.doubleValue else { continue }
            let reset = (w["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            result.windows.append(LimitWindow(minutes: minutes, used: used, resetsAt: reset))
        }
        if let ts = (json["updated_at"] as? NSNumber)?.doubleValue { result.updated = Date(timeIntervalSince1970: ts) }
        guard !result.isEmpty else { return nil }
        guard let dir = json["config_dir"] as? String else {
            // The old snippet doesn't say whose the limits are. Another account's week ends at another time:
            // a weekly reset an hour or more away from this account's own (still ahead) is not this account's.
            let own = caches["claude"]?.read()?.windows.first { $0.minutes == 10080 }?.resetsAt
            let line = result.windows.first { $0.minutes == 10080 }?.resetsAt
            if let own = own, let line = line, own > Date(), abs(own.timeIntervalSince(line)) >= 3600 { return nil }
            return (result, "claude")
        }
        return statusLineOwner(dir).map { (result, $0) }
    }

    /// The account signed in under `dir` (empty: no CLAUDE_CONFIG_DIR), matched by its account id.
    private func statusLineOwner(_ dir: String) -> String? {
        let keys = ["claude"] + accounts.map(LimitsStore.key)
        let path = UsageCache.path(configDir: dir)
        if dirCaches[path] == nil { dirCaches[path] = UsageCache(path: path) }
        _ = dirCaches[path]?.read()
        if let id = dirCaches[path]?.accountID {
            return keys.first { key in
                _ = caches[key]?.read()
                return caches[key]?.accountID == id
            }
        }
        // No account id to go by: only the very same config file counts.
        return keys.first { caches[$0]?.path == path }
    }

    // MARK: Codex

    private func readCodex() -> ProviderLimits? {
        for file in recentRollouts(limit: 6) {
            if let limits = lastRateLimits(in: file) { return limits }
        }
        return nil
    }

    /// Newest rollout files from the last two weeks of day folders (sessions/YYYY/MM/DD).
    private func recentRollouts(limit: Int) -> [String] {
        let fm = FileManager.default
        let calendar = Calendar(identifier: .gregorian)
        var files: [(path: String, date: Date)] = []
        for back in 0..<14 {
            guard let day = calendar.date(byAdding: .day, value: -back, to: Date()) else { continue }
            let c = calendar.dateComponents([.year, .month, .day], from: day)
            let dir = String(format: "%@/%04d/%02d/%02d", codexRoot, c.year ?? 0, c.month ?? 0, c.day ?? 0)
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
                let path = "\(dir)/\(name)"
                if let mtime = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date {
                    files.append((path, mtime))
                }
            }
            if files.count >= limit * 2 { break }
        }
        return files.sorted { $0.date > $1.date }.prefix(limit).map(\.path)
    }

    private func lastRateLimits(in path: String) -> ProviderLimits? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { handle.closeFile() }
        let size = handle.seekToEndOfFile()
        let tail: UInt64 = 1024 * 1024
        handle.seek(toFileOffset: size > tail ? size - tail : 0)
        guard let text = String(data: handle.readDataToEndOfFile(), encoding: .utf8) else { return nil }

        for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\":{") {
            guard let data = line.data(using: .utf8),
                  let entry = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let payload = entry["payload"] as? [String: Any],
                  let rl = payload["rate_limits"] as? [String: Any]
            else { continue }
            var result = ProviderLimits()
            for key in ["primary", "secondary"] {
                guard let w = rl[key] as? [String: Any],
                      let used = (w["used_percent"] as? NSNumber)?.doubleValue,
                      let minutes = (w["window_minutes"] as? NSNumber)?.intValue else { continue }
                let reset = (w["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                result.windows.append(LimitWindow(minutes: minutes, used: used, resetsAt: reset))
            }
            guard !result.isEmpty else { continue }
            result.windows.sort { $0.minutes < $1.minutes }
            result.plan = rl.str("plan_type")
            if let ts = entry["timestamp"] as? String { result.updated = ISO8601DateFormatter.fractional.date(from: ts) }
            return result
        }
        return nil
    }
}

/// Asks a CLI for the account's current limits the way its own apps do: Codex through
/// `codex app-server` (`account/rateLimits/read`), Claude Code through its SDK control
/// protocol (`get_usage`). The CLI keeps its sign-in to itself; one short-lived process per
/// question, JSON lines both ways.
final class AccountProbe {
    let name: String
    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let requests: [[String: Any]]
    private let isReply: ([String: Any]) -> Bool
    private let parse: ([String: Any]) -> ProviderLimits?
    private let queue: DispatchQueue
    private var running = false          // main queue
    private var warned = false
    /// Claude only: the CLI's debug log, where a 429 from the usage endpoint leaves its retry-after.
    private var debugFile: String?
    /// Seconds the usage endpoint asked to wait at the last empty answer, if the CLI said; main queue.
    private(set) var retryAfter: TimeInterval?

    private init(name: String, executable: String, arguments: [String], environment: [String: String] = [:],
                 requests: [[String: Any]], isReply: @escaping ([String: Any]) -> Bool,
                 parse: @escaping ([String: Any]) -> ProviderLimits?) {
        self.name = name
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.requests = requests
        self.isReply = isReply
        self.parse = parse
        queue = DispatchQueue(label: "notchy.limits.\(name)")
    }

    private static func find(_ configured: String, _ candidates: [String]) -> String? {
        let list = configured.isEmpty ? candidates : [(configured as NSString).expandingTildeInPath]
        return list.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func codex(path: String) -> AccountProbe? {
        let home = Paths.home
        guard let exe = find(path, ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "\(home)/.local/bin/codex",
                                    "\(home)/.npm-global/bin/codex"]) else { return nil }
        return AccountProbe(
            name: "codex", executable: exe, arguments: ["app-server"],
            requests: [
                ["method": "initialize", "id": 0,
                 "params": ["clientInfo": ["name": "notchy", "title": "Notchy", "version": "3"]]],
                ["method": "initialized"],
                ["method": "account/rateLimits/read", "id": 1],
            ],
            isReply: { ($0["id"] as? NSNumber)?.intValue == 1 },
            parse: { reply in
                guard let snapshot = (reply["result"] as? [String: Any])?["rateLimits"] as? [String: Any] else { return nil }
                var result = ProviderLimits()
                for key in ["primary", "secondary"] {
                    guard let w = snapshot[key] as? [String: Any],
                          let used = (w["usedPercent"] as? NSNumber)?.doubleValue,
                          let minutes = (w["windowDurationMins"] as? NSNumber)?.intValue else { continue }
                    let reset = (w["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                    result.windows.append(LimitWindow(minutes: minutes, used: used, resetsAt: reset))
                }
                result.plan = snapshot.str("planType")
                return result
            })
    }

    /// Headless, without the user's hooks, MCP servers or a saved session: nothing but the question.
    /// `account`: another sign-in, kept by Claude Code under that account's CLAUDE_CONFIG_DIR.
    static func claude(path: String, account: ClaudeAccount? = nil) -> AccountProbe? {
        let home = Paths.home
        guard let exe = find(path, ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.local/bin/claude",
                                    "\(home)/.claude/local/claude"]) else { return nil }
        var environment = ["CLAUDE_CODE_ENTRYPOINT": "sdk-cli"]
        if let account = account { environment["CLAUDE_CONFIG_DIR"] = (account.configDir as NSString).expandingTildeInPath }
        let probe = AccountProbe(
            name: account.map { "claude:\($0.name)" } ?? "claude", executable: exe,
            arguments: ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                        "--no-session-persistence", "--strict-mcp-config", "--settings", "{\"disableAllHooks\": true}"],
            environment: environment,
            requests: [["type": "control_request", "request_id": "notchy-usage", "request": ["subtype": "get_usage"]]],
            isReply: { ($0["type"] as? String) == "control_response" },
            parse: { reply in
                guard let usage = (reply["response"] as? [String: Any])?["response"] as? [String: Any],
                      let rl = usage["rate_limits"] as? [String: Any] else { return nil }
                var result = ProviderLimits()
                result.windows = AccountProbe.windows(rl)
                result.plan = usage.str("subscription_type")
                return result
            })
        let tag = (account?.name ?? "main").unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        probe.debugFile = "\(NSTemporaryDirectory())notchy-usage-\(tag).log"
        return probe
    }

    /// The usage endpoint's windows, as `get_usage` and the cache in `.claude.json` both carry them.
    /// `utilization` is rounded by the server (23 for 22.8); `utilization_precise`, when there, is the real one.
    static func windows(_ rl: [String: Any]) -> [LimitWindow] {
        var windows: [LimitWindow] = []
        for (key, minutes) in [("five_hour", 300), ("seven_day", 10080)] {
            guard let w = rl[key] as? [String: Any],
                  let used = ((w["utilization_precise"] ?? w["utilization"]) as? NSNumber)?.doubleValue else { continue }
            windows.append(LimitWindow(minutes: minutes, used: used, resetsAt: AccountProbe.date(w["resets_at"])))
        }
        return windows
    }

    /// "2026-09-30T11:10:00.456835+00:00": ISO 8601 with microseconds, which ISO8601DateFormatter can't read.
    static func date(_ value: Any?) -> Date? {
        guard var text = value as? String else { return nil }
        if let dot = text.firstIndex(of: "."), let zone = text[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            text.removeSubrange(dot..<zone)
        }
        return ISO8601DateFormatter().date(from: text)
    }

    /// Calls back on the main queue; nil when the CLI can't tell (signed out, API key, error).
    func fetch(_ done: @escaping (ProviderLimits?) -> Void) {
        guard !running else { return }
        running = true
        queue.async {
            if let file = self.debugFile { try? FileManager.default.removeItem(atPath: file) }
            var result = self.ask().flatMap(self.parse)
            if result?.isEmpty ?? true { result = nil } else {
                result?.windows.sort { $0.minutes < $1.minutes }
                result?.updated = Date()
            }
            let wait = result == nil ? self.debugFile.flatMap { AccountProbe.retryAfter(inDebugLog: $0) } : nil
            if let file = self.debugFile { try? FileManager.default.removeItem(atPath: file) }
            DispatchQueue.main.async {
                self.running = false
                self.retryAfter = wait
                if let wait = wait { log("[limits] \(self.name): usage endpoint busy, next try in \(Int(wait)) s") }
                if result == nil && !self.warned { log("[limits] \(self.name) gave no rate limits"); self.warned = true }
                if result != nil { self.warned = false }
                done(result)
            }
        }
    }

    /// "fetchUtilization: 429 remembered for this bearer; not asking again for 1710s" in the CLI's debug log.
    /// The wording is the CLI's own and may change; then nil, and the caller falls back to its own pause.
    private static func retryAfter(inDebugLog path: String) -> TimeInterval? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let range = text.range(of: #"not asking again for (\d+)s"#, options: .regularExpression) else { return nil }
        let digits = text[range].filter(\.isNumber)
        return TimeInterval(digits).flatMap { $0 > 0 && $0 <= 7200 ? $0 : nil }
    }

    private func ask() -> [String: Any]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments + (debugFile.map { ["--debug-file", $0] } ?? [])
        proc.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
        // npm launchers are node scripts: launchd's PATH has neither node nor Homebrew.
        var env = ProcessInfo.processInfo.environment
        let dir = (executable as NSString).deletingLastPathComponent
        env["PATH"] = [dir, "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        env.merge(environment) { _, new in new }
        proc.environment = env
        let input = Pipe(), output = Pipe()
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        // Let it exit before returning: the CLI writes its debug log on the way out, after the reply.
        defer {
            if proc.isRunning { proc.terminate() }
            let deadline = Date().addingTimeInterval(3)
            while proc.isRunning && Date() < deadline { usleep(50_000) }
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }

        for request in requests {
            guard let data = try? JSONSerialization.data(withJSONObject: request) else { return nil }
            input.fileHandleForWriting.write(data + Data("\n".utf8))
        }
        // Read lines until the reply arrives; a watchdog ends a hung process.
        let watchdog = DispatchWorkItem { if proc.isRunning { proc.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: watchdog)
        defer { watchdog.cancel() }
        var buffer = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { return nil }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                if let reply = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any], isReply(reply) {
                    return reply
                }
            }
        }
    }
}

extension ISO8601DateFormatter {
    static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

/// Claude Code's own copy of the usage endpoint's last answer: `cachedUsageUtilization` in `.claude.json`,
/// written by any process of that account (the app's sessions, the terminal, this probe). Internal to
/// Claude Code, so read defensively: anything unexpected is no data. Parsed again only when the file changes.
final class UsageCache {
    let path: String
    private var stamp: Date?
    private var value: ProviderLimits?
    /// `oauthAccount.accountUuid`: which sign-in this config holds. As fresh as the last read().
    private(set) var accountID: String?

    init(path: String) { self.path = path }

    /// `~/.claude.json` without CLAUDE_CONFIG_DIR, `<dir>/.claude.json` with it.
    /// CLAUDE_CONFIG_DIR=~/.claude keeps using ~/.claude.json while ~/.claude/.claude.json does not exist.
    static func path(configDir: String?) -> String {
        let home = "\(Paths.home)/.claude.json"
        guard let dir = configDir, !dir.isEmpty else { return home }
        let expanded = ((dir as NSString).expandingTildeInPath as NSString).standardizingPath
        let path = "\(expanded)/.claude.json"
        if expanded == "\(Paths.home)/.claude" && !FileManager.default.fileExists(atPath: path) { return home }
        return path
    }

    func read() -> ProviderLimits? {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        if mtime == stamp { return value }
        stamp = mtime
        value = nil
        accountID = nil
        guard let data = FileManager.default.contents(atPath: path),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        accountID = (json["oauthAccount"] as? [String: Any])?["accountUuid"] as? String
        guard let cached = json["cachedUsageUtilization"] as? [String: Any],
              let fetched = (cached["fetchedAtMs"] as? NSNumber)?.doubleValue,
              let utilization = cached["utilization"] as? [String: Any]
        else { return nil }
        var result = ProviderLimits()
        result.windows = AccountProbe.windows(utilization).sorted { $0.minutes < $1.minutes }
        result.updated = Date(timeIntervalSince1970: fetched / 1000)
        value = result.isEmpty ? nil : result
        return value
    }
}

enum LimitFormat {
    /// Whole percent used, rounded down as claude.ai shows it: 22.8 is 22%, and 100% only at the limit.
    static func percent(_ v: Double) -> String { "\(Int(v.rounded(.down)))%" }

    /// "in 35 min", "in 3 d 11 h"
    static func resetIn(_ date: Date?) -> String {
        guard let date = date else { return L.t("reset", "сброшен") }
        let s = max(0, date.timeIntervalSinceNow)
        let m = Int(s / 60)
        if m < 60 { return L.t("resets in \(m) min", "сброс через \(m) мин") }
        let h = m / 60
        if h < 24 { return L.t("resets in \(h) h \(m % 60) min", "сброс через \(h) ч \(m % 60) мин") }
        return L.t("resets in \(h / 24) d \(h % 24) h", "сброс через \(h / 24) д \(h % 24) ч")
    }

    /// When a window resets, short: "11:37" today, "Mon" within a week, "14 Nov" further out.
    static func resetShort(_ date: Date?) -> String {
        guard let date = date else { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: L.russian ? "ru_RU" : "en_US")
        if Calendar.current.isDateInToday(date) {
            f.dateFormat = "HH:mm"
        } else if date.timeIntervalSinceNow < 6 * 86400 {
            f.setLocalizedDateFormatFromTemplate("EEE")
        } else {
            f.setLocalizedDateFormatFromTemplate("dMMM")
        }
        let s = f.string(from: date)
        return "· " + s.prefix(1).uppercased() + s.dropFirst()
    }

    static func updated(_ date: Date?) -> String {
        guard let date = date else { return "" }
        let m = Int(-date.timeIntervalSinceNow / 60)
        if m < 1 { return L.t("updated just now", "обновлено только что") }
        if m < 60 { return L.t("updated \(m) min ago", "обновлено \(m) мин назад") }
        if m < 48 * 60 { return L.t("updated \(m / 60) h ago", "обновлено \(m / 60) ч назад") }
        return L.t("updated \(m / 1440) d ago", "обновлено \(m / 1440) д назад")
    }
}
