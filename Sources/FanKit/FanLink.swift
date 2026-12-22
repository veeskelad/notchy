import Foundation

// One text line each way. To the helper: "status", "ping", "auto", "set <0-100>".
// Back, after every command and on every change: "<version> <auto|manual> <percent> <reason>".

public enum FanLink {
    /// Raise when the helper changes: the app then offers to update the installed one.
    public static let version = 1
    public static let socket = "/var/run/com.notchy.fans.sock"
    public static let installed = "/Library/PrivilegedHelperTools/com.notchy.fans"

    public enum Command: Equatable {
        case status, ping, auto, set(Int)

        public init?(_ line: String) {
            let words = line.split(separator: " ")
            switch (words.first, words.count) {
            case ("status", 1): self = .status
            case ("ping", 1): self = .ping
            case ("auto", 1): self = .auto
            case ("set", 2):
                guard let n = Int(words[1]), (0...100).contains(n) else { return nil }
                self = .set(n)
            default: return nil
            }
        }

        public var line: String {
            switch self {
            case .status: return "status\n"
            case .ping: return "ping\n"
            case .auto: return "auto\n"
            case .set(let n): return "set \(n)\n"
            }
        }
    }

    public struct Status: Equatable {
        public let version: Int
        public let percent: Int?     // nil: macOS is in charge
        public let reason: FanGovernor.Reason

        public init(version: Int = FanLink.version, percent: Int?, reason: FanGovernor.Reason) {
            self.version = version
            self.percent = percent
            self.reason = reason
        }

        public init?(_ line: String) {
            let words = line.split(separator: " ")
            guard words.count == 4, let v = Int(words[0]), let p = Int(words[2]) else { return nil }
            self.init(version: v, percent: words[1] == "manual" ? p : nil,
                      reason: FanGovernor.Reason(rawValue: String(words[3])) ?? .none)
        }

        public var line: String { "\(version) \(percent == nil ? "auto" : "manual") \(percent ?? 0) \(reason.rawValue)\n" }
    }

    public static func address(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8.prefix(MemoryLayout.size(ofValue: addr.sun_path) - 1))
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return addr
    }

    public static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var addr = address(path)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// No SIGPIPE, no blocking: neither side may hang on the other.
    public static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func send(_ line: String, to fd: Int32) -> Bool {
        let bytes = Array(line.utf8)
        return write(fd, bytes, bytes.count) == bytes.count
    }
}
