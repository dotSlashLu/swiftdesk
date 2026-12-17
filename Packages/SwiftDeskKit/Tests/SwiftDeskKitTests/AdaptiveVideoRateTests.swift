import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskKit

final class AdaptiveVideoRateTests: XCTestCase {
    func testCongestionAndGradualRecovery() {
        var policy = VideoRatePolicy()
        func stable() { policy.sample(sent: 60, dropped: 0, sendSeconds: 0.1, rttMs: 20, overdue: false) }
        stable()
        policy.sample(sent: 60, dropped: 0, sendSeconds: 0.1, rttMs: 120, overdue: false)
        XCTAssertGreaterThan(policy.qualityReduction, 0)
        XCTAssertEqual(policy.effectiveFPS(60), 60)
        policy.sample(sent: 60, dropped: 0, sendSeconds: 0.91, rttMs: 24, overdue: false)
        policy.sample(sent: 30, dropped: 4, sendSeconds: 0.2, rttMs: 24, overdue: false)
        XCTAssertLessThan(policy.effectiveFPS(60), 60)
        for _ in 0..<3 { stable() }
        XCTAssertEqual(policy.level, 3)
        stable()
        XCTAssertEqual(policy.level, 2)
        for _ in 0..<10 { stable() }
        XCTAssertEqual(policy.qualityReduction, 0)
        XCTAssertEqual(policy.effectiveFPS(30), 30)
    }

    func testTimeoutFloorAndMissingFeedback() {
        var policy = VideoRatePolicy()
        for _ in 0..<12 { policy.sample(sent: 0, dropped: 0, sendSeconds: 0, rttMs: nil, overdue: true) }
        for _ in 0..<12 { policy.sample(sent: 0, dropped: 0, sendSeconds: 0, rttMs: nil, overdue: false) }
        XCTAssertEqual(policy.effectiveFPS(120), 15)
        XCTAssertEqual(policy.level, 9)
    }
}
