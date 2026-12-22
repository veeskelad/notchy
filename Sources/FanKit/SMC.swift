import Foundation
import IOKit

/// The System Management Controller: fan speeds and sensors. Reading works for any user, writing needs root.
public final class SMC {
    private let connection: io_connect_t

    // The kernel's 80-byte request, addressed by offset so Swift's struct layout can't get in the way.
    private enum At { static let key = 0, size = 28, type = 32, result = 40, command = 42, index = 44, bytes = 48, total = 80 }
    private enum Command { static let read: UInt8 = 5, write: UInt8 = 6, keyAt: UInt8 = 8, info: UInt8 = 9 }

    public init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var c: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &c) == KERN_SUCCESS else { return nil }
        connection = c
    }

    deinit { IOServiceClose(connection) }

    private static func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    private func call(_ fill: (UnsafeMutableRawBufferPointer) -> Void) -> [UInt8]? {
        var input = [UInt8](repeating: 0, count: At.total)
        input.withUnsafeMutableBytes(fill)
        var output = [UInt8](repeating: 0, count: At.total)
        var size = At.total
        let r = IOConnectCallStructMethod(connection, 2, input, At.total, &output, &size)
        guard r == KERN_SUCCESS, output[At.result] == 0 else { return nil }
        return output
    }

    private func info(_ key: String) -> (size: Int, type: UInt32)? {
        guard let o = call({
            $0.storeBytes(of: SMC.code(key), toByteOffset: At.key, as: UInt32.self)
            $0[At.command] = Command.info
        }) else { return nil }
        return o.withUnsafeBytes { (Int($0.load(fromByteOffset: At.size, as: UInt32.self)),
                                    $0.load(fromByteOffset: At.type, as: UInt32.self)) }
    }

    private func read(_ key: String, type: String, size: Int) -> [UInt8]? {
        guard let i = info(key), i.size == size, i.type == SMC.code(type) else { return nil }
        guard let o = call({
            $0.storeBytes(of: SMC.code(key), toByteOffset: At.key, as: UInt32.self)
            $0.storeBytes(of: UInt32(size), toByteOffset: At.size, as: UInt32.self)
            $0[At.command] = Command.read
        }) else { return nil }
        return Array(o[At.bytes..<At.bytes + size])
    }

    private func write(_ key: String, _ bytes: [UInt8]) -> Bool {
        call({
            $0.storeBytes(of: SMC.code(key), toByteOffset: At.key, as: UInt32.self)
            $0.storeBytes(of: UInt32(bytes.count), toByteOffset: At.size, as: UInt32.self)
            $0[At.command] = Command.write
            for (i, b) in bytes.enumerated() { $0[At.bytes + i] = b }
        }) != nil
    }

    public func byte(_ key: String) -> UInt8? { read(key, type: "ui8 ", size: 1)?.first }

    /// Apple silicon stores speeds and temperatures as little-endian floats. Intel's formats are not read.
    public func float(_ key: String) -> Float? {
        guard let b = read(key, type: "flt ", size: 4) else { return nil }
        let v = b.withUnsafeBytes { $0.load(as: Float.self) }
        return v.isFinite ? v : nil
    }

    func setByte(_ key: String, _ v: UInt8) -> Bool { write(key, [v]) }
    func setFloat(_ key: String, _ v: Float) -> Bool { write(key, withUnsafeBytes(of: v) { Array($0) }) }

    /// Every key's name; about two thousand calls, so ask once.
    func keys() -> [String] {
        guard let b = read("#KEY", type: "ui32", size: 4) else { return [] }
        let count = b.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return (0..<min(count, 10_000)).compactMap { i in
            guard let o = call({
                $0.storeBytes(of: i, toByteOffset: At.index, as: UInt32.self)
                $0[At.command] = Command.keyAt
            }) else { return nil }
            let k = o.withUnsafeBytes { $0.load(as: UInt32.self) }
            return String(bytes: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: k >> $0) }, encoding: .ascii)
        }
    }

    public func fans() -> [Fan] {
        (0..<Int(min(byte("FNum") ?? 0, 8))).compactMap { i in
            guard let rpm = float("F\(i)Ac"), let low = float("F\(i)Mn"), let high = float("F\(i)Mx"),
                  low > 0, high > low else { return nil }
            return Fan(id: i, rpm: rpm, low: low, high: high)
        }
    }
}

public struct Fan: Equatable {
    public let id: Int
    public let rpm: Float
    public let low: Float      // the maker's range, read from the SMC; the fans of one Mac differ
    public let high: Float

    public init(id: Int, rpm: Float, low: Float, high: Float) {
        self.id = id
        self.rpm = rpm
        self.low = low
        self.high = high
    }

    /// 0% is the lowest speed the maker allows, not a stopped fan.
    public func target(percent: Int) -> Float { low + (high - low) * Float(min(max(percent, 0), 100)) / 100 }
    public var percent: Int { Int((min(max((rpm - low) / (high - low), 0), 1) * 100).rounded()) }
}
