import XCTest
@testable import FanKit

private final class FakeFans: FanHardware {
    var manual = [false, false]
    var target: [Float] = [0, 0]
    var heat: Float? = 70
    var refuse = false
    var listed = true
    func fans() -> [Fan] { !listed ? [] : [Fan(id: 0, rpm: 2000, low: 1200, high: 5200), Fan(id: 1, rpm: 2000, low: 1200, high: 6200)] }
    func isManual(_ fan: Int) -> Bool? { manual[fan] }
    func setManual(_ fan: Int, _ on: Bool) -> Bool { if refuse { return false }; manual[fan] = on; return true }
    func setTarget(_ fan: Int, _ rpm: Float) -> Bool { if refuse { return false }; target[fan] = rpm; return true }
    func hottest() -> Float? { heat }
}

final class GovernorTests: XCTestCase {
    private let fans = FakeFans()
    private lazy var governor = FanGovernor(fans)

    func testEachFanGetsItsOwnRange() {
        governor.set(50, owner: 1, now: 0)
        XCTAssertEqual(fans.target, [3200, 3700])
        governor.set(0, owner: 1, now: 0)
        XCTAssertEqual(fans.target, [1200, 1200])
        governor.set(900, owner: 1, now: 0)
        XCTAssertEqual(fans.target, [5200, 6200])
        XCTAssertEqual(fans.manual, [true, true])
    }

    func testOnlyTheOwnerLeavingReleases() {
        governor.set(50, owner: 1, now: 0)
        governor.left(2)
        XCTAssertEqual(governor.percent, 50)
        governor.left(1)
        XCTAssertNil(governor.percent)
        XCTAssertEqual(fans.manual, [false, false])
    }

    func testSilenceReleases() {
        governor.set(50, owner: 1, now: 0)
        governor.heard(from: 1, now: 10)
        governor.heard(from: 2, now: 20)   // someone else's ping doesn't count
        governor.tick(now: 24)
        XCTAssertEqual(governor.percent, 50)
        governor.tick(now: 26)
        XCTAssertEqual(governor.reason, .timeout)
        XCTAssertEqual(fans.manual, [false, false])
    }

    func testOverheatMeansFullSpeed() {
        governor.set(50, owner: 1, now: 0)
        fans.heat = 106
        governor.tick(now: 1); governor.tick(now: 3)
        fans.heat = 90
        governor.tick(now: 5)              // a short spike is forgiven
        fans.heat = 106
        governor.tick(now: 7); governor.tick(now: 9)
        for i in 0..<20 { governor.tick(now: 9 + Double(i) / 20) }   // a slider drag wakes the loop often
        XCTAssertEqual(governor.percent, 50)
        governor.tick(now: 11)
        XCTAssertEqual(governor.reason, .overheat)
        XCTAssertEqual(governor.percent, 100)
        XCTAssertEqual(fans.target, [5200, 6200])
        XCTAssertEqual(fans.manual, [true, true])
        governor.left(1)
        XCTAssertEqual(fans.manual, [false, false])
    }

    func testNoSensorsNoManualMode() {
        fans.heat = nil
        governor.set(50, owner: 1, now: 0)
        XCTAssertEqual(governor.reason, .sensors)
        XCTAssertEqual(fans.manual, [false, false])
        fans.heat = 70
        governor.set(50, owner: 1, now: 0)
        fans.heat = nil
        for t in [1, 3, 5] { governor.tick(now: TimeInterval(t)) }
        XCTAssertEqual(governor.reason, .sensors)
    }

    func testTakenBackFanIsAskedAgain() {
        governor.set(50, owner: 1, now: 0)
        fans.manual[1] = false
        governor.tick(now: 2)
        XCTAssertEqual(fans.manual, [true, true])
    }

    func testFailedReleaseIsRetried() {
        governor.set(50, owner: 1, now: 0)
        fans.refuse = true
        governor.left(1)
        XCTAssertTrue(governor.releasePending)
        fans.refuse = false
        governor.tick(now: 2)
        XCTAssertFalse(governor.releasePending)
        XCTAssertEqual(fans.manual, [false, false])
    }

    func testFansThatStoppedBeingListedAreStillReleased() {
        governor.set(50, owner: 1, now: 0)
        fans.listed = false
        governor.left(1)
        XCTAssertEqual(fans.manual, [false, false])
    }

    func testLines() {
        XCTAssertEqual(FanLink.Command("set 40"), .set(40))
        for bad in ["set 101", "set -1", "set", "set 4 4", "F0Tg", ""] { XCTAssertNil(FanLink.Command(bad)) }
        let s = FanLink.Status(percent: 40, reason: .none)
        XCTAssertEqual(FanLink.Status(s.line.trimmingCharacters(in: .newlines)), s)
    }
}
